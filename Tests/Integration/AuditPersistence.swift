import AppKit
import Combine

// Observe the delegate's asynchronous decision without exiting the test process.
@MainActor private final class QuitApplication: NSApplication {
    var decisions = [Bool]()
    override func reply(toApplicationShouldTerminate shouldTerminate: Bool) {
        decisions.append(shouldTerminate)
    }
}

@main
extension Audit {
    static func main() async {
        setbuf(stdout, nil)
        await run {
            try await appQuit()
            try await warning()
            try await lockedCommits()
            try await writerFailures()
            try await removals()
            try await preview()
            try await quit()
            let good = try await unlink()
            try await damaged(good)
            try await schema(good)
            try previewSettings()
        }
    }

    private static func state(_ url: URL) throws -> LibraryState {
        try JSONDecoder().decode(LibraryState.self, from: Data(contentsOf: url))
    }

    private static func warning() async throws {
        let db = directory.appendingPathComponent("warning.json")
        let lock = db.appendingPathExtension("lock")
        try files.createDirectory(at: lock, withIntermediateDirectories: false)
        let store = PlayerStore(libraryURL: db)
        let notice = store.libraryWarning
        try require(notice?.isEmpty == false && !store.persistence.canSave, "Missing lock warning")
        try require(notice == L10n.text("Couldn’t read the library files. Check permissions and restart LumaCast to save changes."),
                    "Initial lock warning did not identify permission error")
        _ = store.createFolder(named: "Keep")
        store.message = "TV connection updated"
        store.retrySaving()
        try require(store.libraryWarning != nil && store.needsSnapshot, "Retry dropped unsaved edit")
        let locked = L10n.text("The library changed or is still locked. Check permissions and reopen it before saving.")
        try require(store.libraryWarning == locked && store.canEditLibrary, "Lock error or editing state")
        try files.removeItem(at: lock)
        let owner = PlayerStore(libraryURL: db)
        try require(owner.persistence.canSave, "Cannot establish competing writer")
        store.retrySaving()
        try require(!store.persistence.canSave && !files.fileExists(atPath: db.path), "Retry bypassed owner")
        try require(store.libraryWarning == locked, "Owner lock reason changed")
        _ = store.createFolder(named: "Later")
        owner.shutdown()
        store.retrySaving()
        try require(await store.flushForQuit(), "Retry after unlock failed")
        try require(try state(db).folders?.map(\.name) == ["Keep", "Later"] && store.libraryWarning == nil, "Retry lost edit")
        store.shutdown()
        print("PASS LC-02 read-only warning survives TV state, retry waits for owner, saved pending edit")
    }

    private static func lockedCommits() async throws {
        enum Edit: CaseIterable { case watch, unwatch, advance, resume, progress }
        let media = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
        let videos = try [1, 2].map { try file("Locked-\($0).mkv", bytes: media).resolvingSymlinksInPath() }
        for edit in Edit.allCases {
            let db = directory.appendingPathComponent("locked-\(edit).json")
            let lock = db.appendingPathExtension("lock")
            let backup = db.appendingPathExtension("backup")
            let checkpoint = db.appendingPathExtension("position")
            let seed = PlayerStore(libraryURL: db)
            seed.add(videos)
            try await wait("locked import") { seed.items.count == 2 && seed.items.first?.info != nil }
            let ids = seed.items.map(\.id)
            seed.selection = ids[0]
            // Resolving a bookmark to another spelling of /tmp can queue an unrelated save.
            for index in ids.indices { seed.queues[PlayerStore.rootQueue]?[index].bookmark = nil }
            seed.commitResume(for: ids[0])
            if edit == .unwatch { seed.setWatched(true, for: ids[1]) }
            try require(await seed.flushForQuit(), "Seed locked library")
            seed.shutdown()
            let before = try [Data(contentsOf: db), Data(contentsOf: backup)]
            try files.removeItem(at: lock)
            try files.createDirectory(at: lock, withIntermediateDirectories: false)
            let store = PlayerStore(libraryURL: db)
            try await wait("locked metadata") { store.items.first?.info != nil }
            let initial = L10n.text("Couldn’t open the library for writing. Check available disk space and permissions.")
            try require(store.canEditLibrary && !store.persistence.canSave && store.libraryWarning == initial,
                        "Unexpected lock warning for \(edit)")
            try require(!store.needsSnapshot, "Unexpected pending changes before \(edit)")
            try require(store.resumeItem(in: nil)?.id == ids[0] && store.items.map(\.watched) == [false, edit == .unwatch],
                        "Invalid locked baseline for \(edit)")

            let resume = edit == .advance || edit == .resume ? ids[1] : ids[0]
            let watched = [edit == .advance, edit == .watch]
            func check(_ player: PlayerStore, position: Double) throws {
                try require(player.items.map(\.id) == ids && player.items.map(\.watched) == watched &&
                            player.resumeItem(in: nil)?.id == resume && player.items.map(\.position) == [position, 0],
                            "Wrong episode, watched flag or clock after \(edit)")
            }
            func checkSaved(position: Double) throws {
                let saved = try state(db)
                let history = saved.resumes?[PlayerStore.rootQueue]
                try require(saved.items.map(\.id) == ids && saved.items.map { $0.watched ?? false } == watched &&
                            history?.itemID == resume && history?.seconds == position && saved.items.map(\.position) == [position, 0],
                            "Saved episode, watched flag or clock lost after \(edit)")
            }
            switch edit {
            case .watch, .unwatch: store.setWatched(edit == .watch, for: ids[1])
            case .advance: store.setWatched(true, for: ids[0])
            case .resume: store.commitResume(for: ids[1])
            case .progress:
                store.currentID = ids[0]
                store.record(12)
                store.checkpointProgress()
            }
            try check(store, position: edit == .progress ? 12 : 0)
            try require(!(await store.flushForQuit()), "Quit dropped locked \(edit)")
            try require(store.needsSnapshot && store.libraryWarning == initial, "Missing pending \(edit)")
            store.retrySaving()
            if edit == .progress { store.record(24) }
            let locked = L10n.text("The library changed or is still locked. Check permissions and reopen it before saving.")
            try require(!(await store.flushForQuit()), "Failed retry allowed quit after \(edit)")
            try require(try store.libraryWarning == locked && store.needsSnapshot && !store.persistence.canSave &&
                        [Data(contentsOf: db), Data(contentsOf: backup)] == before && !files.fileExists(atPath: checkpoint.path),
                        "Failed \(edit) retry hid warning or altered disk")
            let latest: Double = edit == .progress ? 24 : 0
            try check(store, position: latest)
            try files.removeItem(at: lock)
            store.retrySaving()
            try require(await store.flushForQuit(), "Retry after lock repair failed for \(edit)")
            try require(store.libraryWarning == nil && !store.needsSnapshot && store.persistence.canSave,
                        "Retry not acknowledged for \(edit)")
            try check(store, position: latest)
            try checkSaved(position: latest)
            if edit == .progress { store.record(36) }
            store.retrySaving()
            try require(await store.flushForQuit(), "Replay after \(edit)")
            store.shutdown()
            let reopened = PlayerStore(libraryURL: db)
            try check(reopened, position: edit == .progress ? 36 : 0)
            reopened.retrySaving()
            try require(await reopened.flushForQuit(), "Reopened retry after \(edit)")
            try checkSaved(position: edit == .progress ? 36 : 0)
            reopened.shutdown()
        }
        print("Temporary lock blocks quit for watched edits, resume changes and progress until successful retry.")
    }

    private static func appQuit() async throws {
        guard let app = QuitApplication.shared as? QuitApplication,
              let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
              let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              support.resolvingSymlinksInPath().path == URL(fileURLWithPath: home)
                  .appendingPathComponent("Library/Application Support").resolvingSymlinksInPath().path else {
            throw Failure("Disposable AppKit harness required")
        }
        let delegate = LumaCastDelegate()
        let store = delegate.store
        defer { store.shutdown(discardChanges: true) }
        let db = support.appendingPathComponent("LumaCast/queue.json")
        let backup = db.appendingPathExtension("backup")
        await store.restoreTask?.value
        guard let id = store.createFolder(named: "Original") else { throw Failure("Could not edit before quit") }
        store.persist()
        try require(await store.flushForQuit(), "Initial AppKit save failed")
        try files.removeItem(at: backup)
        try files.createDirectory(at: backup, withIntermediateDirectories: false)
        store.renameFolder(id, to: "Unsaved")
        var reopens = 0
        delegate.reopenPlayer = { reopens += 1 }
        let stay = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                if app.modalWindow != nil { app.stopModal(withCode: .alertFirstButtonReturn) }
            }
        }
        RunLoop.main.add(stay, forMode: .modalPanel)
        defer { stay.invalidate() }
        try require(delegate.applicationShouldTerminate(app) == .terminateLater &&
                    delegate.applicationShouldTerminate(app) == .terminateLater, "Delegate quit synchronously")
        try await wait("Stay reopens window") { app.decisions == [false] && reopens == 1 }
        stay.invalidate()
        try require(!store.shuttingDown && store.persistence.canSave && store.needsSnapshot, "Stay closed session or writer")
        try files.removeItem(at: backup)
        store.renameFolder(id, to: "Latest")
        try require(delegate.applicationShouldTerminate(app) == .terminateLater, "Retry did not defer termination")
        try await wait("single quit acknowledgement") { app.decisions.count == 2 }
        try require(try app.decisions == [false, true] && store.shuttingDown && !store.persistence.canSave &&
                    state(db).folders?.first?.name == "Latest", "Delegate acknowledged stale state")
        print("AppKit repeated quit deferred, Stay reopened once and later quit acknowledged the latest manifest")
    }

    private static func quit() async throws {
        for discard in [false, true] {
            let db = directory.appendingPathComponent("quit-\(discard).json")
            let copy = db.appendingPathExtension("backup")
            let store = PlayerStore(libraryURL: db)
            guard let id = store.createFolder(named: "Original") else { throw Failure("Folder not created") }
            let video = try file("Quit-\(discard).mp4")
            store.add([video])
            try await wait("quit fixture") { store.items.count == 1 }
            let item = store.items[0].id
            store.currentID = item
            store.resumeItems[id] = item
            store.persist()
            store.record(14)
            store.checkpointProgress()
            try require(await store.flushForQuit(), "Initial save failed")
            let original = try Data(contentsOf: db)
            try files.moveItem(at: copy, to: db.appendingPathExtension("safe"))
            try files.createDirectory(at: copy, withIntermediateDirectories: false)
            store.renameFolder(id, to: "Unsaved")
            try require(!(await store.flushForQuit()), "Quit accepted failed rotation")
            try require(store.libraryWarning != nil && store.needsSnapshot && !store.shuttingDown, "Failed save reported success")
            let competing = PlayerStore(libraryURL: db)
            try require(competing.persistence.inUseByAnotherInstance, "Stay released lock")
            competing.shutdown()
            store.renameFolder(id, to: "Stayed")
            if !discard {
                try files.removeItem(at: copy)
                store.retrySaving()
                store.renameFolder(id, to: "Latest")
                store.record(27)
                try require(await store.flushForQuit(), "Retry did not finish")
                try require(!store.needsSnapshot && store.libraryWarning == nil, "Retry unacknowledged")
            }
            store.shutdown(discardChanges: discard)
            store.shutdown()
            if discard {
                try require(try Data(contentsOf: db) == original, "Discard changed previous primary")
                try files.removeItem(at: copy)
            }
            let restored = PlayerStore(libraryURL: db)
            try require(restored.persistence.canSave && restored.folders.first?.name == (discard ? "Original" : "Latest"),
                        "Shutdown lost latest acknowledged edit")
            try require(restored.item(item)?.position == (discard ? 14 : 27), "Stale checkpoint won")
            restored.shutdown()
        }
        print("PASS LC-03 failed rotation blocks quit, Stay keeps lock, retry includes later edits, discard preserves bytes")
    }

    private static func unlink() async throws -> Data {
        let db = directory.appendingPathComponent("unlink.json")
        let backup = db.appendingPathExtension("backup")
        let store = PlayerStore(libraryURL: db)
        let shows = try folder("Shows")
        let movie = try file("Test.mp4", in: shows)
        let sibling = try folder("Sibling")
        _ = try file("Other.mp4", in: sibling)
        guard let parent = store.createFolder(named: "Parent"),
              let linked = store.linkFolder(at: shows, parentID: parent),
              let empty = store.linkFolder(at: try folder("Empty"), parentID: parent),
              let other = store.linkFolder(at: sibling) else { throw Failure("Cannot create linked tree") }
        try await wait("linked listings") { store.queues[linked]?.count == 1 && store.queues[other]?.count == 1 }
        store.folderPlaybackSettings[linked] = .init(audioLanguage: "en")
        store.folderPlaybackSettings[empty] = .init(audioLanguage: "en")
        store.folderPlaybackSettings[other] = .init(audioLanguage: "ru")
        store.collapsedFolderIDs.insert(parent)
        store.persist()
        try require(await store.flushForQuit(), "Linked fixture save failed")
        let prior = try Data(contentsOf: db)
        let original = try state(db)
        try require(original.folders?.count == 4 && original.items.count == 2, "Linked fixture incomplete")
        store.deleteFolder(parent)
        try require(await store.flushForQuit(), "Unlink failed")
        store.shutdown()
        for url in [db, backup] {
            let copy = try state(url)
            try require(copy.folders?.map(\.id) == [other] && copy.items.map(\.folderID) == [other], "Removed subtree remains")
            try require(copy.folderPlaybackSettings == [other: .init(audioLanguage: "ru")], "Settings lost or leaked")
            try require(copy.collapsedFolderIDs?.contains(parent) != true &&
                        copy.folders?.first?.initialHistorySource != empty, "Stale folder association")
            for id in [parent, linked, empty] {
                try require(copy.savedSelections?[id] == nil && copy.resumes?[id] == nil, "History references deleted queue")
            }
        }
        try require(try Data(contentsOf: movie) == Data([1]), "Unlink removed video")
        try Data("broken".utf8).write(to: db)
        let restored = PlayerStore(libraryURL: db)
        try require(restored.folders.map(\.id) == [other] && restored.message.contains("Sibling"), "Unexpected restore preview")
        try await wait("restored listing") { restored.queues[other]?.count == 1 }
        try require(restored.monitors[linked] == nil && restored.monitors[empty] == nil, "Unlinked monitor restarted")
        restored.shutdown()
        print("PASS LC-05 parent, empty and populated links removed from both copies, sibling and media preserved")
        return prior
    }

    private static func damaged(_ good: Data) async throws {
        let db = directory.appendingPathComponent("damaged.json")
        let backup = db.appendingPathExtension("backup")
        var object = try JSONSerialization.jsonObject(with: good) as! [String: Any]
        object["items"] = ["broken", 1, [:] as [String: String]] as [Any]
        let bad = try JSONSerialization.data(withJSONObject: object)
        try bad.write(to: db)
        try good.write(to: backup)
        for _ in 0..<2 {
            let store = PlayerStore(libraryURL: db)
            let message = store.libraryWarning ?? ""
            try require(store.persistence.recoveryPending && store.persistence.canRecoverBackup &&
                        message.contains("3") && message.contains("2") && message.contains("Shows"), "Missing recovery counts")
            store.retrySaving()
            store.shutdown()
            try require(try Data(contentsOf: db) == bad && Data(contentsOf: backup) == good, "Recovery rotated copies")
        }
        let choice = PlayerStore(libraryURL: db)
        choice.retrySaving(confirmRecovery: true)
        try require(await choice.flushForQuit(), "Explicit restore failed")
        choice.shutdown()
        try require(try state(db).items.count == 2, "Backup rows lost")
        let archived = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("damaged.json.damaged-") }
        try require(archived.contains { (try? Data(contentsOf: $0)) == bad }, "Damaged original was not archived")
        print("PASS LC-04 0/3 readable, backup 2, preserved bytes through restart, explicit recovery archived damage")
    }

    private static func schema(_ good: Data) async throws {
        var object = try JSONSerialization.jsonObject(with: good) as! [String: Any]
        object["formatVersion"] = nil
        let legacy = try JSONSerialization.data(withJSONObject: object)
        for primary in [true, false] {
            let db = directory.appendingPathComponent("future-\(primary).json")
            let backup = db.appendingPathExtension("backup")
            let position = db.appendingPathExtension("position")
            object["formatVersion"] = 2
            object["future"] = ["keep": true]
            if !primary { object["items"] = "new layout" }
            let future = try JSONSerialization.data(withJSONObject: object)
            let copies = [(db, primary ? future : legacy), (backup, primary ? legacy : future), (position, Data([5]))]
            for (url, bytes) in copies { try bytes.write(to: url) }
            let store = PlayerStore(libraryURL: db)
            try require(store.persistence.incompatible && !store.persistence.canSave && store.libraryWarning != nil,
                        "Future format accepted")
            if let folder = store.folders.first { store.renameFolder(folder.id, to: "Overwrite") }
            if let selected = store.selection {
                store.currentID = selected
                store.resumeItems[store.displayedQueue] = selected
                store.confirmedPosition = 29
            }
            store.checkpointProgress()
            store.currentID = nil
            try checkPreview(store)
            store.retrySaving()
            try require(store.libraryWarning == L10n.text("This library requires a newer version of LumaCast. Saving is disabled."),
                        "Future format warning changed")
            store.persist()
            store.checkpointProgress()
            store.shutdown()
            for (url, bytes) in copies { try require(try Data(contentsOf: url) == bytes, "Future data changed") }
        }
        let old = try file("legacy.json", bytes: legacy)
        let fault = WriterFault()
        fault.arm(.migrate)
        let blocked = PlayerStore(libraryURL: old, beforeLibraryWrite: { try fault.check($0) })
        try require(try fault.hits == 1 && !blocked.persistence.canSave && Data(contentsOf: old) == legacy &&
                    blocked.libraryWarning == L10n.text("Couldn’t open the library for writing. Check available disk space and permissions."),
                    "Failed migration changed bytes or omitted warning")
        blocked.shutdown()
        try require(try Data(contentsOf: old) == legacy, "Migration retried on shutdown")
        let migrated = PlayerStore(libraryURL: old)
        migrated.persist()
        try require(await migrated.flushForQuit(), "Legacy migration blocked")
        migrated.shutdown()
        try require(try state(old).formatVersion == 1 && state(old).items.count == 2, "Legacy rows lost")
        print("PASS LC-06 future primary and undecodable future backup keep 3 files byte-identical, legacy migrates")
    }
}

private final class WriterFault: @unchecked Sendable {
    typealias Operation = LibraryPersistence.WriteOperation
    private let lock = NSLock()
    private var target: Operation?
    private var count = 0

    var hits: Int { lock.withLock { count } }

    func arm(_ operation: Operation?) {
        lock.withLock {
            target = operation
            count = 0
        }
    }

    func check(_ operation: Operation) throws {
        try lock.withLock {
            if operation == target {
                count += 1
                throw CocoaError(.fileWriteNoPermission)
            }
        }
    }
}

extension Audit {
    private static let denied = L10n.text("Couldn’t save the library. LumaCast needs write permission.")

    private static func writerFailures() async throws {
        for operation: WriterFault.Operation in [.backup, .rotate, .primary] {
            for existing in [false, true] {
                let db = directory.appendingPathComponent("write-\(operation)-\(existing).json")
                let copy = db.appendingPathExtension("backup")
                let fault = WriterFault()
                let store = PlayerStore(libraryURL: db, beforeLibraryWrite: { try fault.check($0) })
                guard let id = store.createFolder(named: "Original") else { throw Failure("Seed write") }
                if existing {
                    try require(await store.flushForQuit(), "Initial write")
                    store.renameFolder(id, to: "Prior")
                    try require(await store.flushForQuit(), "Second write")
                }
                let before = try existing ? [Data(contentsOf: db), Data(contentsOf: copy)] : []
                fault.arm(operation)
                store.renameFolder(id, to: "Pending")
                try require(!(await store.flushForQuit()), "Quit allowed failed \(operation)")
                try require(fault.hits == 1 && store.libraryWarning == denied && store.needsSnapshot &&
                            store.folders.map(\.name) == ["Pending"], "Missing \(operation) error")
                if existing {
                    try require(try [Data(contentsOf: db), Data(contentsOf: copy)] == before &&
                                state(db).folders?.map(\.name) == ["Prior"], "Failed \(operation) replaced committed state")
                } else {
                    try require(!files.fileExists(atPath: db.path) && !files.fileExists(atPath: copy.path), "Phantom first save")
                }
                fault.arm(nil)
                store.retrySaving()
                store.renameFolder(id, to: "Newer")
                try require(await store.flushForQuit(), "Newer write not acknowledged")
                try require(try state(db).folders?.map(\.name) == ["Newer"] && store.libraryWarning == nil, "Stale acknowledgement")
                store.shutdown()
                let reopened = PlayerStore(libraryURL: db)
                reopened.retrySaving()
                try require(await reopened.flushForQuit(), "Replay after reopen")
                try require(try reopened.folders.map(\.id) == [id] && state(db).folders?.map(\.name) == ["Newer"], "Replayed stale save")
                reopened.shutdown()
            }
        }
        print("First and subsequent backup, rotation and replacement failures preserve both versions. Retry saved one newer edit.")
    }

    private static func removals() async throws {
        for subtree in [false, true] {
            for operation: WriterFault.Operation in [.redact, .removeCheckpoint] {
                let root = try folder("remove-\(subtree)-\(operation)")
                let db = root.appendingPathComponent("queue.json")
                let copy = db.appendingPathExtension("backup")
                let position = db.appendingPathExtension("position")
                let fault = WriterFault()
                let store = PlayerStore(libraryURL: db, beforeLibraryWrite: { try fault.check($0) })
                let source = try folder("Source", in: root)
                let movie = try file("Old.mp4", in: source)
                guard let sibling = store.createFolder(named: "Untouched"),
                      let parent = store.createFolder(named: "Parent") else { throw Failure("Removal fixture") }
                let queue: UUID
                if subtree {
                    guard let empty = store.linkFolder(at: try folder("Empty", in: root), parentID: parent),
                          let populated = store.linkFolder(at: source, parentID: parent) else { throw Failure("Link subtree") }
                    store.setFolderSettings(.init(audioLanguage: "en"), in: empty)
                    store.setFolderSettings(.init(audioLanguage: "ru"), in: populated)
                    queue = populated
                } else {
                    queue = parent
                    store.add([movie])
                }
                try await wait("removal import") { store.items.count == 1 }
                let id = store.items[0].id
                store.currentID = id
                store.commitResume(for: id)
                store.record(14)
                try require(await store.flushForQuit(), "Save before removal")
                store.checkpointProgress()
                await store.persistence.awaitWrites()
                let previous = try Data(contentsOf: position)
                let prior = try Data(contentsOf: db)
                fault.arm(.checkpoint)
                store.record(26)
                store.checkpointProgress()
                await store.persistence.awaitWrites()
                try require(try fault.hits == 1 && Data(contentsOf: position) == previous && Data(contentsOf: db) == prior &&
                            state(db).items.first?.position == 14 && store.item(id)?.position == 26, "Checkpoint failure lost progress")
                try await wait("fallback snapshot") { (try? state(db).items.first?.position) == 26 }
                await store.persistence.awaitWrites()
                try require(store.libraryWarning == nil && !store.needsSnapshot, "Fallback not acknowledged")
                fault.arm(nil)
                store.record(32)
                store.checkpointProgress()
                await store.persistence.awaitWrites()
                let checkpoint = try Data(contentsOf: position)
                let fields = try JSONSerialization.jsonObject(with: checkpoint) as! [String: Any]
                try require(fields["seconds"] as? Int == 32 && fields["itemID"] as? String == id.uuidString,
                            "Checkpoint retry did not store progress")
                store.currentID = nil
                let before = try [Data(contentsOf: db), Data(contentsOf: copy)]
                if subtree {
                    let seed = try state(db)
                    try require(seed.folders?.count == 4 && seed.folderPlaybackSettings?.count == 2 &&
                                seed.folders?.filter { $0.bookmark != nil }.count == 2, "Unlink fixture lacks linked state")
                }
                fault.arm(operation)
                if subtree { store.deleteFolder(parent) } else { store.remove([id]) }
                try require(!(await store.flushForQuit()), "Cleanup failed silently")
                try require(try fault.hits == 1 && store.needsSnapshot && store.item(id) == nil &&
                            Data(contentsOf: position) == checkpoint, "Missing pending cleanup")
                if operation == .redact {
                    try require(try store.libraryWarning == denied && [Data(contentsOf: db), Data(contentsOf: copy)] == before &&
                                state(db).items.map(\.id) == [id], "Redaction changed committed state")
                } else {
                    try require(try store.libraryWarning == L10n.text("The library was saved, but an obsolete playback checkpoint couldn’t be removed.") &&
                                state(db).items.isEmpty && state(copy).items.isEmpty &&
                                state(db).revision != nil && state(db).revision == store.libraryRevision, "Cleanup rolled back a committed write")
                }
                fault.arm(nil)
                store.renameFolder(sibling, to: "Newer")
                store.retrySaving()
                try require(await store.flushForQuit(), "Cleanup retry failed")
                try require(!files.fileExists(atPath: position.path) && store.libraryWarning == nil, "Obsolete progress left on disk")
                for path in [db, copy] {
                    let result = try state(path)
                    try require(result.items.isEmpty && result.resumes?[queue] == nil && result.savedSelections?[queue] == nil &&
                                result.folders?.contains { $0.id == sibling } == true &&
                                result.folders?.count == (subtree ? 1 : 2) && result.folderPlaybackSettings?.isEmpty != false,
                                "Removal affected unrelated state or left history")
                }
                store.retrySaving()
                try require(await store.flushForQuit(), "Replay removal")
                store.shutdown()
                try checkpoint.write(to: position)
                try Data("damaged".utf8).write(to: db)
                let restored = PlayerStore(libraryURL: db)
                try require(restored.item(id) == nil && restored.resumeItems[queue] == nil &&
                            restored.folders.first?.name == "Newer", "Backup revived removed item or lost newer edit")
                if subtree { restored.deleteFolder(parent) } else { restored.remove([id]) }
                restored.retrySaving()
                try require(await restored.flushForQuit(), "Recovery replay")
                restored.shutdown()
                try require(try state(db).items.isEmpty && state(copy).items.isEmpty && Data(contentsOf: movie) == Data([1]),
                            "Replayed cleanup changed disk or restored rows")
            }
        }
        print("Checkpoint fallback and retry. Independent remove and deleteFolder failures before redaction and after commit, then backup recovery.")
    }

    private static func checkPreview(_ store: PlayerStore) throws {
        let ids = store.items.map(\.id)
        let selection = store.selection
        let preferences = store.preferences
        let settings = store.folderPlaybackSettings
        let folders = store.folders.map(\.id)
        if let selection, let item = store.item(selection) {
            let watched = item.watched
            let position = item.position
            let clock = store.confirmedPosition
            store.currentID = selection
            store.setWatched(!watched, for: selection)
            store.record(position + 1)
            store.checkpointProgress()
            store.persist()
            store.currentID = nil
            try require(item.watched == watched && item.position == position && store.confirmedPosition == clock,
                        "Preview accepted a watched or playback progress change")
        }
        store.removeSelectedRow()
        store.setFolderSettings(.init(audioLanguage: "de"), in: store.displayedQueue)
        store.refreshLinkedFolders(afterActivation: true)
        primaryTransportAction(store)
        try require(!store.canEditLibrary && !store.canUsePrimaryTransport && store.currentID == nil &&
                    store.items.map(\.id) == ids && store.selection == selection &&
                    store.preferences == preferences && store.folderPlaybackSettings == settings &&
                    store.folders.map(\.id) == folders && store.monitors.isEmpty &&
                    store.manualFileMonitor == nil && !store.needsSnapshot, "A preview action mutated the library")
    }

    private static func previewSettings() throws {
        for name in ["settings", "future-true", "future-false"] {
            let path = directory.appendingPathComponent(name + ".json")
            let backup = path.appendingPathExtension("backup")
            if name == "settings" {
                try Data(#"{"items":["bad"]}"#.utf8).write(to: path)
                try files.copyItem(at: directory.appendingPathComponent("seed.json"), to: backup)
            }
            let originals = try [Data(contentsOf: path), Data(contentsOf: backup)]
            let store = PlayerStore(libraryURL: path)
            let preferences = store.preferences
            let selection = store.selection
            let selections = store.savedSelections
            var changes = 0
            let observation = store.objectWillChange.sink { changes += 1 }
            try require(!store.canEditLibrary && selection != nil, "Read-only settings fixture")
            print("Checking read-only selection for " + name)
            store.selection = nil
            try require(store.selection == selection, "Read-only selection changed")
            print("Checking read-only preferences for " + name)
            store.preferences.nextEpisode = preferences.nextEpisode == .stop ? .immediately : .stop
            store.preferences.keepAwake = preferences.keepAwake == .system ? .whileStreaming : .system
            observation.cancel()
            try require(store.preferences == preferences && store.selection == selection &&
                        store.savedSelections == selections && changes == 0 &&
                        !store.needsSnapshot, "Read-only edits escaped preview")
            store.shutdown()
            try require(try [Data(contentsOf: path), Data(contentsOf: backup)] == originals,
                        "Preview settings changed a protected copy")
        }
    }

    private static func preview() async throws {
        let seed = directory.appendingPathComponent("seed.json")
        let linked = try folder("Preview")
        let movie = try file("Preview.mp4")
        let extra = try file("Additional.mp4")
        let destination = try folder("After-consent")
        let store = PlayerStore(libraryURL: seed)
        guard let link = store.linkFolder(at: linked) else { throw Failure("Link preview") }
        store.selectFolder(nil)
        store.add([movie])
        try await wait("preview import") { store.items.count == 1 }
        let id = store.items[0].id
        store.currentID = id
        store.commitResume(for: id)
        store.record(18)
        try require(await store.flushForQuit(), "Seed preview")
        store.shutdown()
        let good = try Data(contentsOf: seed)
        var object = try JSONSerialization.jsonObject(with: good) as! [String: Any]
        let row = (object["items"] as! [Any])[0]
        for rows: [Any] in [[], ["bad", row]] {
            object["items"] = rows
            let path = try file("survivors-\(rows.count).json", bytes: JSONSerialization.data(withJSONObject: object))
            try good.write(to: path.appendingPathExtension("backup"))
            let loaded = PlayerStore(libraryURL: path)
            try require(!loaded.persistence.recoveryPending && loaded.canEditLibrary &&
                        loaded.items.map(\.id) == (rows.isEmpty ? [] : [id]), "Empty or partly recoverable input rejected")
            loaded.shutdown()
        }
        object["items"] = ["bad"]
        let bad = try JSONSerialization.data(withJSONObject: object)
        for operation: WriterFault.Operation in [.archive, .primary] {
            let path = try file("consent-\(operation).json", bytes: bad)
            let backup = path.appendingPathExtension("backup")
            try good.write(to: backup)
            let fault = WriterFault()
            let preview = PlayerStore(libraryURL: path, beforeLibraryWrite: { try fault.check($0) })
            let warning = L10n.text("No readable videos out of \(1). Backup contains \(1) videos. Linked folders: \(1).")
            try require(preview.selection == id && preview.resumeItem(in: nil)?.position == 18 &&
                        preview.libraryWarning == warning + " · Preview", "Missing original selection, history or preview counts")
            preview.openFilesFromFinder([extra], directories: [destination])
            try checkPreview(preview)
            fault.arm(operation)
            preview.retrySaving(confirmRecovery: true)
            preview.retrySaving(confirmRecovery: true)
            await preview.persistence.awaitWrites()
            try require(try fault.hits == 1 && preview.libraryWarning == denied && preview.persistence.recoveryPending &&
                        !preview.canEditLibrary && preview.monitors.isEmpty && preview.items.map(\.id) == [id] &&
                        Data(contentsOf: path) == bad && Data(contentsOf: backup) == good, "Recovery fault lost protected originals")
            fault.arm(nil)
            preview.retrySaving(confirmRecovery: true)
            try require(await preview.flushForQuit(), "Consent retry failed")
            try require(preview.monitors[link] != nil && preview.libraryWarning == nil && preview.selectedFolder?.name == "After-consent" &&
                        preview.queues[PlayerStore.rootQueue]?.count == 2, "Deferred Finder event or monitoring missing after consent")
            preview.shutdown()
            let reopened = PlayerStore(libraryURL: path)
            reopened.retrySaving(confirmRecovery: true)
            try require(reopened.resumeItem(in: nil)?.id == id && reopened.item(id)?.position == 18 &&
                        reopened.queues[PlayerStore.rootQueue]?.count == 2 && reopened.folders.count == 2, "Preview command redacted recovery history")
            reopened.selectFolder(nil)
            reopened.selection = id
            reopened.removeSelectedRow()
            try require(reopened.item(id) == nil && reopened.items.count == 1, "Removal unavailable after consent")
            reopened.shutdown()
        }
        print("Zero, empty and one surviving row. Preview commands, archive and save failures, consent retry and deferred mixed open.")
    }
}
