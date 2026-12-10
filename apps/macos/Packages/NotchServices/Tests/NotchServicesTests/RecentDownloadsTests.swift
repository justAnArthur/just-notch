import Foundation
import Testing
@testable import NotchServices

@Suite("Recent files: downloads under way", .serialized)
struct RecentDownloadsTests {
    @Test func firefoxPlaceholderWaitsForTheDownloadToFinish() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("recent-files-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let key = RecentFilesService.folderKey(.downloads)
        UserDefaults.standard.set(folder.path, forKey: key)
        defer {
            UserDefaults.standard.removeObject(forKey: key)
            try? FileManager.default.removeItem(at: folder)
        }

        // Firefox (and Zen): an empty file under the final name, the bytes in `name.part`.
        let final = folder.appendingPathComponent("report.pdf")
        let part = folder.appendingPathComponent("report.pdf.part")
        try Data().write(to: final)
        try Data(repeating: 1, count: 1024).write(to: part)
        var (state, _) = RecentFilesService.read(previous: [:], cleared: [:], now: Date())
        #expect(state.files.map(\.name) == [])
        #expect(state.downloads.map(\.name) == ["report.pdf"])

        // Finished: the part replaces the placeholder.
        try FileManager.default.removeItem(at: final)
        try FileManager.default.moveItem(at: part, to: final)
        (state, _) = RecentFilesService.read(previous: [:], cleared: [:], now: Date())
        #expect(state.files.map(\.name) == ["report.pdf"])
        #expect(state.downloads.isEmpty)
    }
}
