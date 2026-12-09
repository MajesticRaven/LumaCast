import Darwin
import Foundation

extension SessionChecks {
    static func checkLinkedRootRemoval(in scratch: URL) async throws {
        let fm = FileManager.default
        guard let temp = ProcessInfo.processInfo.environment["TMPDIR"],
              URL(fileURLWithPath: temp).lastPathComponent.hasPrefix("lumacast-sessions.") else {
            throw CheckError.failure("use the isolated session test launcher")
        }
        let expectedHome = URL(fileURLWithPath: temp).appendingPathComponent("home", isDirectory: true).standardizedFileURL
        try expect(fm.homeDirectoryForCurrentUser.standardizedFileURL.path == expectedHome.path,
                   "root removal tests require a disposable home under TMPDIR")
        let trash = expectedHome.appendingPathComponent(".Trash", isDirectory: true)
        try fm.createDirectory(at: trash, withIntermediateDirectories: true)
        for mode in ["trash-live", "trash-closed", "delete-live", "delete-closed", "ancestor-live", "ancestor-closed",
                     "legacy-delete-closed", "legacy-moved-closed"] {
            let top = scratch.appendingPathComponent(mode, isDirectory: true)
            let root = mode.hasPrefix("ancestor") ? top.appendingPathComponent("Series/Season", isDirectory: true) : top
            let film = root.appendingPathComponent("Episode.mkv")
            let db = scratch.appendingPathComponent(mode + ".json")
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            try Data([1]).write(to: film)
            var store = PlayerStore(libraryURL: db)
            let id = store.linkFolder(at: root)!
            try await until("capture directory identity and episode") {
                store.folders.first { $0.id == id }?.rootIdentity != nil && store.queues[id]?.count == 1
            }
            let episode = store.queues[id]![0].id
            store.setWatched(true, for: episode)
            let child = store.createFolder(named: "Independent collection", parentID: id)!
            store.selectFolder(id)
            store.persist()
            store.persistence.finishWrites()
            if mode.hasSuffix("closed") { store.shutdown() }
            if mode.hasPrefix("legacy") {
                var old = try JSONSerialization.jsonObject(with: Data(contentsOf: db)) as! [String: Any]
                var records = old["folders"] as! [[String: Any]]
                for i in records.indices { records[i].removeValue(forKey: "rootIdentity") }
                old["folders"] = records
                try JSONSerialization.data(withJSONObject: old).write(to: db, options: .atomic)
                if mode == "legacy-moved-closed" { try fm.moveItem(at: film, to: scratch.appendingPathComponent("retained-episode.mkv")) }
            }
            if mode.hasPrefix("trash") {
                try fm.moveItem(at: root, to: trash.appendingPathComponent(mode))
            } else { try fm.removeItem(at: top) }
            if mode.hasSuffix("closed") { store = PlayerStore(libraryURL: db) }
            else { store.refreshLinkedFolders() }
            if mode == "legacy-moved-closed" {
                try await until("legacy root with a surviving episode stays unavailable") { store.folderUnavailable(id) }
                try expect(store.item(episode)?.watched == true, "a surviving legacy inode must preserve history")
                store.shutdown()
                continue
            }
            try await until("confirmed removed linked root " + mode, seconds: 9) {
                store.folderUnavailable(id) && store.queues[id]?.isEmpty == true
            }
            try expect(store.resumeItem(in: id) == nil && store.completedSeries[id] == nil
                       && store.folders.contains(where: { $0.id == child })
                       && store.folders.first(where: { $0.id == id })?.directoryURL?.standardizedFileURL.path == root.standardizedFileURL.path,
                       "clear only removed series history and retain the original link and other collections")
            store.shutdown()
            for file in [db, db.appendingPathExtension("backup")] where fm.fileExists(atPath: file.path) {
                let saved = try JSONDecoder().decode(LibraryState.self, from: Data(contentsOf: file))
                try expect(!saved.items.contains(where: { $0.id == episode && $0.watched == true }),
                           "deleted root cannot persist a watched flag in primary or recovery state")
            }
        }

        // Simulate the same mount point belonging to a different recently mounted disk.
        let missing = scratch.appendingPathComponent("other-volume")
        try fm.createDirectory(at: missing, withIntermediateDirectories: true)
        try Data([1]).write(to: missing.appendingPathComponent("Kept.mkv"))
        let db = scratch.appendingPathComponent("other-volume.json")
        let first = PlayerStore(libraryURL: db)
        let id = first.linkFolder(at: missing)!
        try await until("capture source volume") { first.queues[id]?.count == 1 }
        let watched = first.queues[id]![0].id
        first.setWatched(true, for: watched)
        first.shutdown()
        var saved = try JSONSerialization.jsonObject(with: Data(contentsOf: db)) as! [String: Any]
        var folders = saved["folders"] as! [[String: Any]]
        var identity = folders[0]["rootIdentity"] as! [String: Any]
        identity["volumeUUID"] = UUID().uuidString.lowercased()
        folders[0]["rootIdentity"] = identity
        folders[0].removeValue(forKey: "bookmark")
        saved["folders"] = folders
        try JSONSerialization.data(withJSONObject: saved).write(to: db, options: .atomic)
        try fm.removeItem(at: missing)
        let reopened = PlayerStore(libraryURL: db)
        defer { reopened.shutdown() }
        try await until("different volume is unavailable") { reopened.folderUnavailable(id) }
        try expect(reopened.queues[id]?.first?.watched == true && reopened.queues[id]?.first?.id == watched,
                   "mismatched volume preserves the series and its watched flag")
        folders[0]["rootIdentity"] = "unreadable identity"
        saved["folders"] = folders
        let legacyDB = scratch.appendingPathComponent("unknown-root.json")
        try JSONSerialization.data(withJSONObject: saved).write(to: legacyDB)
        let unknown = PlayerStore(libraryURL: legacyDB)
        defer { unknown.shutdown() }
        try await until("folder with no reliable identity is unavailable") { unknown.folderUnavailable(id) }
        try expect(unknown.queues[id]?.first?.id == watched && unknown.queues[id]?.first?.watched == true,
                   "an unreadable filesystem identity cannot discard the folder")
        if geteuid() != 0 { try await checkPartlyReadableRoot(in: scratch) }
        print("PASS linked root Trash, verified deletion and ancestors, legacy bookmark migration, retained moved episodes, offline volume and recovery manifests")
    }

    private static func checkPartlyReadableRoot(in scratch: URL) async throws {
        let fm = FileManager.default
        let root = scratch.appendingPathComponent("partly-readable", isDirectory: true)
        let blocked = root.appendingPathComponent("Season 2", isDirectory: true)
        let readable = root.appendingPathComponent("Season 20", isDirectory: true)
        for directory in [blocked, readable] { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
        let a = blocked.appendingPathComponent("Blocked.mp4")
        let b = readable.appendingPathComponent("Readable.mp4")
        let removed = readable.appendingPathComponent("Removed.mp4")
        let added = readable.appendingPathComponent("New.mp4")
        for file in [a, b, removed] { try Data([1]).write(to: file) }
        let db = scratch.appendingPathComponent("partly-readable.json")
        let store = PlayerStore(libraryURL: db)
        defer { store.shutdown() }
        guard let queue = store.linkFolder(at: root) else { throw CheckError.failure("link partly readable series") }
        try await until("import episodes from both seasons") { store.queues[queue]?.count == 3 }
        guard let saved = store.items.first(where: { $0.title == "Blocked" }),
              let good = store.items.first(where: { $0.title == "Readable" }) else { throw CheckError.failure("linked episodes") }
        saved.position = 46
        good.position = 33
        store.commitResume(for: good.id)
        try expect(chmod(blocked.path, 0) == 0, "deny access to one linked subtree")
        defer { _ = chmod(blocked.path, 0o700) }
        try fm.removeItem(at: removed)
        try Data([2]).write(to: added)
        store.refreshLinkedFolder(queue)
        try await until("readable sibling adds and removes entries during denied access") {
            let titles = Set(store.items.map(\.title))
            return titles == ["Blocked", "Readable", "New"]
        }
        try expect(!store.folderUnavailable(queue) && store.item(saved.id)?.position == 46,
                   "keep saved rows inside the unreadable subtree")

        // A proven hard link cannot be distinguished from an unverified move
        // out of the unreadable subtree until that directory can be scanned.
        try expect(chmod(blocked.path, 0o700) == 0, "allow fixture rename")
        let relocated = readable.appendingPathComponent("Relocated.mp4")
        try fm.moveItem(at: a, to: relocated)
        try expect(chmod(blocked.path, 0) == 0, "keep source subtree inaccessible during the scan")
        guard let priorAddedID = store.items.first(where: { $0.title == "New" })?.fileID else {
            throw CheckError.failure("new episode identity")
        }
        try Data([3]).write(to: added, options: .atomic)
        store.refreshLinkedFolder(queue)
        try await until("scan sibling while a move source is inaccessible") {
            store.items.contains { $0.title == "New" && $0.fileID != priorAddedID }
        }
        try expect(store.item(saved.id)?.position == 46 && !store.items.contains(where: { $0.title == "Relocated" }),
                   "do not assign a new UUID to a possible move from an unreadable subtree")
        store.shutdown()

        let reopened = PlayerStore(libraryURL: db)
        defer { reopened.shutdown() }
        reopened.selectDevice(UPnP.receiver)
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        try Data([4]).write(to: readable.appendingPathComponent("After restart.mp4"))
        try await until("reopened series scans readable episodes") { reopened.items.contains(where: { $0.title == "After restart" }) }
        try expect(!reopened.folderUnavailable(queue) && reopened.item(saved.id)?.position == 46,
                   "launch while a subtree is unreadable preserves history")
        reopened.resumePlayback(in: queue)
        try await until("resume a readable episode despite an unreadable sibling") { reopened.phase == .playing && reopened.currentID == good.id }
        try expect(reopened.position == 33, "resume position of readable sibling is intact")
        reopened.stopPlayback()
        await reopened.commandTail?.value
        try expect(chmod(blocked.path, 0o700) == 0, "allow scanning the blocked subtree")
        try await until("retry reconciles the move and retains its saved position", seconds: 10) {
            reopened.item(saved.id)?.title == "Relocated" && reopened.item(saved.id)?.position == 46
        }
        print("PASS partial linked scans retain unreadable history and keep readable seasons and playback available")
    }
}
