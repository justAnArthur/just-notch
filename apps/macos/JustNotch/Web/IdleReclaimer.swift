import AppKit
import Darwin
import WebKit

/// WebKit keeps the memory a busy island used (layer backing stores, its malloc) long after the island goes
/// quiet: 40–48 MB fresh, 100–130 MB after an hour of use. When a panel has shown nothing for a while,
/// this reloads its page, which gives that back. The page has to agree (`window.__notch.idle()`: no
/// activity, flash or open sheet), so a running timer or what's playing is never interrupted; an idle
/// island on a notched display is black on the black notch, so the reload can't be seen.
///
/// The app's own process can grow too, and not by our code: on macOS 26 libnotify's
/// `com.apple.notify.background.local.notification` queue can get stuck in a `mach_msg` that never returns,
/// and every system notification delivered after that queues behind it for good (1.12.1 after four days: 590k
/// blocks, 92 MB of malloc, growing 14 a second). Nothing in the process can unstick it, so when the app is
/// over `appThreshold` and every panel is idle the same way, the app relaunches itself.
@MainActor
final class IdleReclaimer {
    static let quietFor: TimeInterval = debugOverride("NOTCH_RECLAIM_AFTER") ?? 10 * 60
    /// Below this the page is about as small as a fresh one; a reload would gain nothing.
    static let threshold = UInt64(debugOverride("NOTCH_RECLAIM_ABOVE_MB") ?? 90) * 1024 * 1024
    static let interval: TimeInterval = min(60, quietFor)
    /// Fresh, the app is 30–55 MB; after days of normal use under 80.
    static let appThreshold = UInt64(debugOverride("NOTCH_RELAUNCH_ABOVE_MB") ?? 200) * 1024 * 1024

    private static func debugOverride(_ name: String) -> Double? {
        #if DEBUG
        ProcessInfo.processInfo.environment[name].flatMap(Double.init)
        #else
        nil
        #endif
    }

    private let panels: () -> [PanelController]
    private let reload: (WKWebView) -> Void
    private let relaunch: () -> Void
    private var timer: Timer?
    private var relaunching = false

    /// `relaunch` is called when the app itself is over `appThreshold` and every page agreed it's idle.
    init(panels: @escaping () -> [PanelController], reload: @escaping (WKWebView) -> Void, relaunch: @escaping () -> Void) {
        self.panels = panels
        self.reload = reload
        self.relaunch = relaunch
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        timer?.tolerance = Self.interval / 4
    }

    private func check() {
        let now = Date()
        let panels = panels()
        let idle = panels.filter { panel in
            // The pill on a display without a notch is visible: it would blink.
            panel.isQuiet && now.timeIntervalSince(panel.lastActive) >= Self.quietFor
                && (panel.geometry.hasNotch || panel.steppedAside || panel.geometry.quiet || panel.geometry.mode == .hidden)
        }
        if !relaunching, !panels.isEmpty, idle.count == panels.count, let app = Self.footprint(of: getpid()), app > Self.appThreshold {
            return relaunchIfIdle(idle, footprint: app)
        }
        for panel in idle {
            let webView = panel.webView
            guard let footprint = Self.footprint(of: webView), footprint > Self.threshold else { continue }
            webView.evaluateJavaScript("window.__notch?.idle?.() === true") { [weak self] result, _ in
                MainActor.assumeIsolated {
                    guard let self, result as? Bool == true, panel.isQuiet, !webView.isLoading else { return }
                    log.info("reclaiming an idle page: \(footprint / 1_048_576, privacy: .public) MB")
                    self.reload(webView)
                }
            }
        }
    }

    /// Every page has to answer idle, as for a reload.
    private func relaunchIfIdle(_ panels: [PanelController], footprint: UInt64) {
        var pending = panels.count
        var allIdle = true
        for panel in panels {
            panel.webView.evaluateJavaScript("window.__notch?.idle?.() === true") { [weak self] result, _ in
                MainActor.assumeIsolated {
                    allIdle = allIdle && result as? Bool == true && panel.isQuiet
                    pending -= 1
                    guard pending == 0, allIdle, let self, !self.relaunching else { return }
                    self.relaunching = true
                    log.info("relaunching: the app is at \(footprint / 1_048_576, privacy: .public) MB")
                    self.relaunch()
                }
            }
        }
    }

    /// The physical footprint of the web view's content process, as Activity Monitor's Memory column shows it.
    static func footprint(of webView: WKWebView) -> UInt64? {
        let selector = NSSelectorFromString("_webProcessIdentifier")
        guard webView.responds(to: selector),
              let pid = (webView.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value, pid > 0
        else { return nil }
        return footprint(of: pid)
    }

    static func footprint(of pid: pid_t) -> UInt64? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? info.ri_phys_footprint : nil
    }
}
