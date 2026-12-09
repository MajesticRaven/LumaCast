import Darwin
import Foundation

private struct DirectoryFailure: Error { var message: String }

@main @MainActor
struct SeriesDirectoryChecks {
    static func wait(_ message: String, timeout: Double = 5, until ready: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !ready() {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw DirectoryFailure(message: message) }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    static func run() async throws {
        let fm = FileManager.default
        let temporary = fm.temporaryDirectory.appendingPathComponent("watch-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: temporary) }
        let root = temporary.appendingPathComponent("Series", isDirectory: true)
        let season = root.appendingPathComponent("Season 1", isDirectory: true)
        try fm.createDirectory(at: season, withIntermediateDirectories: true)
        let e10 = season.appendingPathComponent("E10.mkv")
        let e2 = season.appendingPathComponent("E2.MP4")
        try Data([10]).write(to: e10)
        try Data([2]).write(to: e2)
        try Data([1]).write(to: season.appendingPathComponent("notes.txt"))
        try Data([1]).write(to: season.appendingPathComponent(".hidden.mkv"))
        let package = season.appendingPathComponent("Archive.app", isDirectory: true)
        try fm.createDirectory(at: package, withIntermediateDirectories: true)
        try Data([1]).write(to: package.appendingPathComponent("Preview.mkv"))
        try fm.createSymbolicLink(at: season.appendingPathComponent("Duplicate.mkv"), withDestinationURL: e2)
        try fm.createSymbolicLink(at: season.appendingPathComponent("cycle"), withDestinationURL: root)

        var last: SeriesDirectorySnapshot?
        var notifications = 0
        let monitor = SeriesDirectoryMonitor(url: root) { value in
            last = value
            notifications += 1
        }
        defer { monitor.stop() }
        try await wait("natural initial snapshot") { last?.files.map(\.url.lastPathComponent) == ["E2.MP4", "E10.mkv"] }
        let priorIdentity = last!.files[1].fileID
        let e3 = season.appendingPathComponent("E3.avi")
        try Data([3]).write(to: e3)
        try await wait("automatic recursive add") { last?.files.count == 3 }
        let renamed = season.appendingPathComponent("E11.mkv")
        try fm.moveItem(at: e10, to: renamed)
        try await wait("rename retains stable file identity") {
            last?.files.last?.url.lastPathComponent == "E11.mkv" && last?.files.last?.fileID == priorIdentity
        }
        let season2 = root.appendingPathComponent("Season 2", isDirectory: true)
        try fm.createDirectory(at: season2, withIntermediateDirectories: false)
        try Data([12]).write(to: season2.appendingPathComponent("E1.mp4"))
        try await wait("detect new season with new episodes") { last?.files.count == 4 }
        try Data([13]).write(to: season2.appendingPathComponent("E2.mp4"))
        try await wait("new nested directory is watched") { last?.files.count == 5 }
        try fm.removeItem(at: e3)
        try await wait("automatic delete") { last?.files.count == 4 }
        if geteuid() != 0 {
            func unreadableSeason() -> Bool {
                last?.unreadableSubtrees.map { URL(fileURLWithPath: $0).lastPathComponent } == [season2.lastPathComponent]
            }
            try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: season2.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: season2.path) }
            try await wait("unreadable subtree must not make its root unavailable") {
                unreadableSeason() && last?.files.map(\.url.lastPathComponent) == ["E2.MP4", "E11.mkv"]
            }
            try Data([3]).write(to: e3)
            try await wait("readable siblings still receive updates") {
                last?.files.map(\.url.lastPathComponent) == ["E2.MP4", "E3.avi", "E11.mkv"]
                    && unreadableSeason()
            }
            try fm.removeItem(at: e3)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: season2.path)
            try await wait("restore unreadable subtree", timeout: 8) { last?.unreadableSubtrees.isEmpty == true && last?.files.count == 4 }
        }
        let newURL = temporary.appendingPathComponent("moved")
        try fm.moveItem(at: root, to: newURL)
        // The store should retain its own last list while the monitor reports nil.
        try await wait("offline root reports unavailability") { last == nil }
        try fm.moveItem(at: newURL, to: root)
        try await wait("reconnect missing root without user interaction", timeout: 8) { last?.files.count == 4 }
        let oldFile = last!.files[0]
        try Data([1, 3, 4]).write(to: oldFile.url, options: .atomic)
        monitor.refresh()
        try await wait("same path replacement refresh") {
            last?.files[0].modificationStamp != oldFile.modificationStamp && last?.files[0].fileID != oldFile.fileID
        }
        let nested = season2.appendingPathComponent("Archive", isDirectory: true)
        try fm.moveItem(at: season, to: nested)
        try await wait("directory move invalidates cached paths and retains all episodes") {
            let moved = last?.files.filter { $0.url.deletingLastPathComponent().lastPathComponent == "Archive" }
            return last?.files.count == 4 && moved?.map(\.url.lastPathComponent) == ["E2.MP4", "E11.mkv"]
        }
        try fm.removeItem(at: nested)
        try await wait("deleted season evicts its cached listings") {
            last?.files.map(\.url.lastPathComponent) == ["E1.mp4", "E2.mp4"]
        }
        let oldSeason = temporary.appendingPathComponent("Previous season", isDirectory: true)
        try fm.moveItem(at: season2, to: oldSeason)
        try fm.createSymbolicLink(at: season2, withDestinationURL: oldSeason)
        try await wait("a season replaced by a symlink cannot publish files outside the linked root") { last?.files.isEmpty == true }
        try fm.removeItem(at: season2)
        try fm.createDirectory(at: season2, withIntermediateDirectories: false)
        try Data([9]).write(to: season2.appendingPathComponent("Replacement.mp4"))
        try await wait("a different directory reusing the same pathname gets its own listing and watch") {
            last?.files.map(\.url.lastPathComponent) == ["Replacement.mp4"]
        }
        try Data([10]).write(to: season2.appendingPathComponent("Continuation.mp4"))
        try await wait("subsequent edits in the replacement season are still observed") { last?.files.count == 2 }
        let stableCount = notifications
        monitor.refresh()
        try await Task.sleep(nanoseconds: 700_000_000)
        guard notifications == stableCount else { throw DirectoryFailure(message: "unchanged list delivered unnecessarily") }
        monitor.stop()
        try fm.removeItem(at: root)
        try await Task.sleep(nanoseconds: 700_000_000)
        guard notifications == stableCount else { throw DirectoryFailure(message: "received callback after stop") }
        print("PASS linked directory automatic add/remove/rename, natural ordering, new seasons, replacement, offline recovery and detach")
    }

    static func main() async {
        do { try await run() }
        catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
    }
}
