import AppKit
import Sparkle

/// Sparkle's standard updater: its own windows install, the bridge's `updater.*` checks and follows along.
/// Releases are ad-hoc signed; Sparkle accepts them on the EdDSA signature alone (`SUPublicEDKey`).
@MainActor
final class Updater: NSObject {
    /// Every step of an update session, for the pages (`updater.state`).
    var onState: ((UpdateState) -> Void)?
    /// The status menu's Check for Updates…, renamed while a scheduled check's update waits.
    weak var menuItem: NSMenuItem?

    private var controller: SPUStandardUpdaterController!
    private var checks: [CheckedContinuation<UpdateState, Never>] = []
    private var found: SUAppcastItem?
    /// An update a scheduled check found, waiting as a gentle reminder: its session stays open until the user acts.
    private var waiting: SUAppcastItem?
    /// An update downloaded in the background, waiting to install on quit, and the block that installs it now.
    /// Its session stays open until then, so Sparkle starts no other check meanwhile.
    private var staged: (item: SUAppcastItem, installNow: () -> Void)?
    /// A check that never hears back (a session Sparkle keeps open, a stalled connection) answers after this.
    private static let checkTimeout: Duration = .seconds(30)

    /// Builds without a real key (local ones, until the key is generated) never start Sparkle: it would fail loudly.
    private let enabled = (Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String).map { !$0.hasPrefix("__") } ?? false

    override init() {
        super.init()
        controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        if enabled {
            controller.startUpdater()
        } else {
            log.info("updates off: this build has no Sparkle public key")
        }
    }

    var canCheck: Bool { enabled && controller.updater.canCheckForUpdates }

    /// Sparkle's own scheduled check (once a day), as Settings shows it.
    var automaticChecks: Bool {
        get { enabled && controller.updater.automaticallyChecksForUpdates }
        set { if enabled { controller.updater.automaticallyChecksForUpdates = newValue } }
    }

    /// Downloads a found update in the background and installs it on quit.
    var automaticDownloads: Bool {
        get { enabled && controller.updater.automaticallyDownloadsUpdates }
        set { if enabled { controller.updater.automaticallyDownloadsUpdates = newValue } }
    }

    /// The last check, scheduled or not; nil before the first one.
    var lastChecked: Date? { enabled ? controller.updater.lastUpdateCheckDate : nil }

    /// `updater.preferences`: lastChecked in milliseconds since 1970, as JavaScript dates count.
    var preferences: UpdaterPreferences {
        UpdaterPreferences(automaticChecks: automaticChecks, automaticDownloads: automaticDownloads,
                           lastChecked: lastChecked.map { ($0.timeIntervalSince1970 * 1000).rounded() })
    }

    /// The standard flow: Sparkle's alert, download and Install and Relaunch.
    func install() {
        guard enabled else { return }
        if let staged { return staged.installNow() }
        // An agent app's windows stay behind the frontmost app unless it activates first.
        NSApp.activate(ignoringOtherApps: true)
        controller.checkForUpdates(nil)
    }

    /// Asks the appcast without UI.
    func check() async -> UpdateState {
        guard enabled else { return .error(Self.offMessage) }
        // A scheduled check already found one: Sparkle won't start another session while it waits.
        if let waiting { return available(waiting) }
        if let staged { return available(staged.item) }
        // A scheduled check may be running: let it finish rather than refuse.
        for _ in 0..<30 where controller.updater.sessionInProgress || !controller.updater.canCheckForUpdates {
            try? await Task.sleep(for: .seconds(1))
            if let staged { return available(staged.item) }
        }
        guard controller.updater.canCheckForUpdates, !controller.updater.sessionInProgress else {
            return .error("Sparkle is still busy with an update. Quit Just Notch and open it again to finish it.")
        }
        return await withCheckedContinuation { continuation in
            checks.append(continuation)
            found = nil
            controller.updater.checkForUpdateInformation()
            Task { [weak self] in
                try? await Task.sleep(for: Self.checkTimeout)
                self?.answerChecks(.error("Couldn't reach the update server. Check your connection and try again."))
            }
        }
    }

    private func answerChecks(_ state: UpdateState) {
        let pending = checks
        checks = []
        pending.forEach { $0.resume(returning: state) }
    }

    /// The version Sparkle last installed: the next launch running it shows What's New once.
    static let installedKey = "updater.installedVersion"

    /// True once, on the first launch of a version Sparkle just installed.
    static func justUpdated() -> Bool {
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        guard let installed = UserDefaults.standard.string(forKey: installedKey), installed == current else { return false }
        UserDefaults.standard.removeObject(forKey: installedKey)
        return true
    }

    static let offMessage = "This copy doesn't update itself. Get new versions from the website."

    /// What went wrong, in words a buyer understands; Sparkle's own text goes to the log.
    static func message(for error: NSError) -> String {
        log.error("update: \(error.domain, privacy: .public) \(error.code) \(error.localizedDescription, privacy: .public)")
        let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
        if error.domain == NSURLErrorDomain || underlying?.domain == NSURLErrorDomain {
            return "Couldn't reach the update server. Check your connection and try again."
        }
        switch error.domain == SUSparkleErrorDomain ? SUError(rawValue: OSStatus(error.code)) : nil {
        case .appcastError, .appcastParseError, .downloadError:
            return "Couldn't reach the update server. Try again later."
        case .signatureError, .validationError:
            return "The update didn't pass its security check, so it wasn't installed. Try again later."
        case .installationWriteNoPermissionError:
            return "Just Notch can't replace itself where it is. Move it to Applications and try again."
        case .installationError, .installationCanceledError, .relaunchError, .unarchivingError:
            return "The update couldn't be installed. Quit Just Notch and try again."
        default:
            return "Something went wrong while updating. Try again later."
        }
    }

    private func available(_ item: SUAppcastItem) -> UpdateState {
        .available(item.displayVersionString, notes: item.itemDescription)
    }

    private func remind(_ item: SUAppcastItem?) {
        menuItem?.title = item.map { "Update to \($0.displayVersionString)…" } ?? "Check for Updates…"
    }
}

extension Updater: SPUUpdaterDelegate {
    /// The feed with a fresh query each check: GitHub's CDN keeps serving releases/latest/download/appcast.xml from
    /// before a release for a while, so a Check Now right after one found nothing until it was clicked again.
    func feedURLString(for updater: SPUUpdater) -> String? {
        guard let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              var parts = URLComponents(string: feed) else { return nil }
        parts.queryItems = (parts.queryItems ?? []) + [URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970)))]
        return parts.string
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        found = item
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate item: SUAppcastItem, state: SPUUserUpdateState) {
        switch choice {
        case .skip: onState?(.idle)
        case .dismiss: onState?(available(item))
        default: break
        }
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        onState?(.downloading(0))
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        onState?(.downloading(1))
    }

    /// Settings and the menu offer it as available; Install… runs `immediateInstallHandler` (install and relaunch).
    /// Returning true keeps Sparkle from reminding on its own; it still installs on quit.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        staged = (item, immediateInstallHandler)
        remind(item)
        onState?(available(item))
        return true
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        UserDefaults.standard.set(item.displayVersionString, forKey: Updater.installedKey)
        onState?(.ready(item.displayVersionString))
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        let error = error as NSError?
        let code = error?.domain == SUSparkleErrorDomain ? error.map { SUError(rawValue: OSStatus($0.code)) } : nil
        let noUpdate = code == .noUpdateError
        // Closing Sparkle's window or putting the install off ends the session without failing it.
        let failure = noUpdate || code == .installationCanceledError || code == .installationAuthorizeLaterError ? nil : error
        guard updateCheck == .updateInformation else {
            if noUpdate { onState?(.idle) } else if let failure { onState?(.error(Self.message(for: failure))) }
            return
        }
        let state: UpdateState = if let failure { .error(Self.message(for: failure)) } else { found.map(available) ?? .idle }
        answerChecks(state)
    }
}

/// A status bar app has no Dock icon to badge: a scheduled check's update waits in the status menu instead.
extension Updater: @preconcurrency SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if state.userInitiated { return NSApp.activate(ignoringOtherApps: true) }
        waiting = update
        remind(update)
        onState?(available(update))
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        remind(nil)
    }

    func standardUserDriverWillFinishUpdateSession() {
        waiting = nil
        remind(nil)
    }
}

/// `UpdaterPreferences`.
struct UpdaterPreferences: Encodable {
    var automaticChecks: Bool
    var automaticDownloads: Bool
    /// Encoded as `null` before the first check, as the contract says.
    var lastChecked: Double?

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(automaticChecks, forKey: .automaticChecks)
        try container.encode(automaticDownloads, forKey: .automaticDownloads)
        try container.encode(lastChecked, forKey: .lastChecked)
    }

    private enum CodingKeys: String, CodingKey { case automaticChecks, automaticDownloads, lastChecked }
}

/// `updater.setPreferences`: only the switches the page changed.
struct UpdaterPreferencesParams: Decodable {
    var automaticChecks: Bool?
    var automaticDownloads: Bool?
}
