import Foundation

extension SessionChecks {
    static func checkExplicitRemoval(in scratch: URL) async throws {
        let db = scratch.appendingPathComponent("manual-removal.json")
        let video = scratch.appendingPathComponent("shared-episode.mkv")
        try Data([0]).write(to: video)
        let store = PlayerStore(libraryURL: db)
        defer { store.shutdown() }
        func addWatchedCopy() async throws -> UUID {
            store.add([video])
            try await until("manual episode imported") { store.items.count == 1 }
            let id = store.items[0].id
            store.setWatched(true, for: id)
            return id
        }
        let kept = try await addWatchedCopy()
        let folder = store.createFolder(named: "Removed folder")!
        _ = store.createFolder(named: "Nested folder", parentID: folder)
        let nested = try await addWatchedCopy()
        _ = store.createFolder(named: "Other queue")
        let single = try await addWatchedCopy()
        store.persist()
        store.persistence.finishWrites()
        store.remove([single])
        store.deleteFolder(folder)
        store.shutdown()

        for file in [db, db.appendingPathExtension("backup")] {
            let saved = try JSONDecoder().decode(LibraryState.self, from: Data(contentsOf: file))
            try expect(!saved.items.contains { $0.id == single || $0.id == nested },
                       "deleted watched rows are absent from normal and recovery manifests")
            try expect(saved.items.contains { $0.id == kept && $0.watched == true },
                       "another queue keeps its independent copy of the same file")
        }
        let reopened = PlayerStore(libraryURL: db)
        defer { reopened.shutdown() }
        try expect(reopened.item(kept)?.watched == true && reopened.item(nested) == nil && reopened.item(single) == nil,
                   "deletions and the remaining watch mark survive relaunch")
        try expect(FileManager.default.fileExists(atPath: video.path), "library cleanup preserves the video on disk")
        print("PASS removing a watched row or nested folder cleans primary and backup and preserves other queues")
    }
}
