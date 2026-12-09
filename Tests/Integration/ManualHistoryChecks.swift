import Darwin
import Foundation

extension SessionChecks {
    static func checkManualContentChanges(in root: URL) async throws {
        let directory = root.appendingPathComponent("manual-in-place")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let film = directory.appendingPathComponent("A.mp4"), other = directory.appendingPathComponent("B.mp4")
        try Data([0]).write(to: film)
        try Data([0]).write(to: other)
        let state = directory.appendingPathComponent("library.json")
        let store = PlayerStore(libraryURL: state)
        let duration = MediaTools.probeDuration
        defer { MediaTools.probeDuration = duration; store.shutdown() }
        store.add([film, other])
        try await until("initial manual metadata") { store.items.count == 2 && store.items[0].info?.duration == duration }
        let id = store.items[0].id
        let neighbour = store.items[1].id
        store.setMetadataViewport([neighbour], in: nil)
        try await until("unselected manual row has a duration") { store.item(neighbour)?.listDuration == duration }
        let initialIdentity = store.items[0].fileID
        guard let i = store.index(id) else { throw CheckError.failure("manual fixture") }
        store[i].subtitleIndex = 3
        store[i].audioIndex = 2
        store[i].wantsRemux = true
        let captions = directory.appendingPathComponent("A.srt")
        try Data("1\n00:00:00,000 --> 00:00:01,000\nCaption\n".utf8).write(to: captions)
        store[i].externalSubtitle = SubtitleAttachment(url: captions, bookmark: nil)
        store[i].position = 27
        store.commitResume(for: id)
        store.relink(id, to: film)
        try expect(store.item(id)?.subtitleIndex == 3 && store.item(id)?.audioIndex == 2 &&
                   store.item(id)?.externalSubtitle?.url == captions && store.item(id)?.wantsRemux == true,
                   "finding the same file preserves track settings and its external subtitles")
        store.relink(id, to: other)
        try expect(store.item(id)?.url == film && store.resumeItem(in: nil)?.position == 27,
                   "relink to a file already in the queue preserves both rows")
        MediaTools.probeDuration = duration + 40
        let neighbouringFile = try FileHandle(forWritingTo: other)
        try neighbouringFile.seekToEnd()
        try neighbouringFile.write(contentsOf: Data([7]))
        try neighbouringFile.close()
        store.manualFileMonitor?.refresh(neighbour)
        try await until("rewritten neighbour invalidates its duration without loading full metadata") {
            store.item(neighbour)?.listDuration == duration + 40 && store.item(neighbour)?.info == nil
        }
        let handle = try FileHandle(forWritingTo: film)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([1, 2, 3]))
        try handle.close()
        store.manualFileMonitor?.refresh(id)
        try await until("rewritten manual file refreshes visible metadata") {
            store.item(id)?.info?.duration == duration + 40
        }
        try expect(store.item(id)?.fileID == initialIdentity && store.item(id)?.subtitleIndex == nil &&
                   store.resumeItem(in: nil)?.position == 27, "same file preserves history and drops stale stream indices")
        store.scheduleSave()
        store.persist()
        let revision = store.libraryRevision
        try await Task.sleep(for: .milliseconds(500))
        try expect(revision != nil && store.libraryRevision == revision,
                   "explicit snapshot subsumes pending debounce without rotating away the backup")
        print("PASS manual content refresh, duplicate relink refusal and coalesced library commits")
    }

    static func checkManualHistory(in root: URL) async throws {
        try await checkManualContentChanges(in: root)
        try await checkManualOverwrite(in: root)
        let fm = FileManager.default
        let directory = root.appendingPathComponent("manual-disk-events", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let scratchHome = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("home", isDirectory: true)
        try expect(fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path == scratchHome.resolvingSymlinksInPath().path,
                   "manual Trash test requires the disposable suite home")
        let trash = scratchHome.appendingPathComponent(".Trash", isDirectory: true)
        try fm.createDirectory(at: trash, withIntermediateDirectories: true)
        func movie(_ name: String) throws -> URL {
            let file = directory.appendingPathComponent(name + ".mp4")
            try Data([0]).write(to: file)
            return file
        }
        let old = try movie("A"), replace = try movie("B"), unplayed = try movie("C"), offline = try movie("D"), moved = try movie("E")
        let state = root.appendingPathComponent("manual-history.json")
        let store = PlayerStore(libraryURL: state)
        defer { store.shutdown() }
        guard let hidden = store.createFolder(named: "Hidden") else { throw CheckError.failure("create manual queue") }
        store.add([old, replace, unplayed, offline, moved], in: PlayerStore.rootQueue)
        store.add([old], in: hidden)
        store.selectFolder(nil)
        try await until("manual entries monitored in root and hidden folder") {
            store.items.count == 5 && store.queues[hidden]?.count == 1
        }
        guard let oldID = store.items.first(where: { $0.url == old })?.id,
              let duplicate = store.queues[hidden]?.first?.id,
              let original = store.items.first(where: { $0.url == replace })?.id,
              let unused = store.items.first(where: { $0.url == unplayed })?.id,
              let offlineID = store.items.first(where: { $0.url == offline })?.id,
              let moveID = store.items.first(where: { $0.url == moved })?.id else {
            throw CheckError.failure("manual identifiers")
        }
        store.setWatched(true, for: oldID)
        store.item(duplicate)?.position = 48
        store.commitResume(for: duplicate)
        try fm.removeItem(at: old)
        try await until("unlink clears both copies, including a hidden manual folder", seconds: 10) {
            store.item(oldID) == nil && store.item(duplicate) == nil && store.resumeItem(in: hidden) == nil
        }
        store.selectDevice(UPnP.receiver)
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        store.play(moveID)
        try await until("manual file playing") { store.phase == .playing }
        store.relink(moveID, to: moved)
        try expect(store.phase == .playing && store.hosted?.id == moveID, "finding the same file keeps active playback")
        let renamed = directory.appendingPathComponent("E renamed.mp4")
        try fm.moveItem(at: moved, to: renamed)
        try await until("rename preserves episode and live source URL", seconds: 10) {
            store.item(moveID)?.url.standardizedFileURL == renamed.standardizedFileURL &&
            store.hosted?.source.media.url.standardizedFileURL == renamed.standardizedFileURL
        }
        store.stopPlayback()
        await store.commandTail?.value
        store.setWatched(true, for: moveID)
        try fm.moveItem(at: renamed, to: trash.appendingPathComponent(renamed.lastPathComponent))
        try await until("Trash is not followed as a rename", seconds: 10) { store.item(moveID) == nil }
        store.setWatched(true, for: original)
        if let index = store.index(original) { store[index].subtitleIndex = 3 }
        let other = try movie("replacement")
        guard rename(other.path, replace.path) == 0 else { throw CheckError.failure("replace manual file") }
        try await until("new physical file has a new identity and empty history", seconds: 10) {
            store.item(original) == nil && store.items.contains { $0.url == replace && !$0.watched && $0.position == 0 && $0.subtitleIndex == nil }
        }
        try fm.removeItem(at: unplayed)
        store.setWatched(true, for: offlineID)
        // A mounted disk occupying another volume's saved path must not invalidate its history.
        if let i = store.index(offlineID) { store[i].fileID = UUID().uuidString.lowercased() + ":1:0:0" }
        store.updateManualFileMonitoring()
        try fm.removeItem(at: offline)
        store.refreshLinkedFolders()
        try await Task.sleep(nanoseconds: 850_000_000)
        try expect(store.item(unused) != nil && store.item(offlineID)?.watched == true,
                   "unwatched missing files can be relinked and a mismatched volume keeps watched history")
        // Startup must also recognize deletion while LumaCast was closed.
        guard let replacement = store.items.first(where: { $0.url == replace }) else { throw CheckError.failure("new manual row") }
        store.setWatched(true, for: replacement.id)
        store.shutdown()
        try fm.removeItem(at: replace)
        let restored = PlayerStore(libraryURL: state)
        defer { restored.shutdown() }
        try await until("startup clears missing manual history", seconds: 10) { restored.item(replacement.id) == nil }
        try expect(restored.item(offlineID)?.watched == true && restored.item(unused) != nil,
                   "offline and relinkable rows survive restart")
        let legacyFile = try movie("legacy-replacement")
        let oldDate = Date(timeIntervalSince1970: 1_680_000_000.125)
        try fm.setAttributes([.creationDate: oldDate], ofItemAtPath: legacyFile.path)
        guard let bookmark = FileAccess.makeBookmark(legacyFile),
              let stored = URL.resourceValues(forKeys: [.creationDateKey], fromBookmarkData: bookmark)?.creationDate else {
            throw CheckError.failure("legacy bookmark should retain birth time")
        }
        let legacyID = UUID(), legacyState = root.appendingPathComponent("legacy-manual-history.json")
        let manifest: [String: Any] = ["items": [["id": legacyID.uuidString, "url": legacyFile.absoluteString,
                    "bookmark": bookmark.base64EncodedString(), "position": 29, "watched": true]], "autoNext": false]
        try JSONSerialization.data(withJSONObject: manifest).write(to: legacyState)
        let substitute = try movie("legacy-substitute")
        try fm.setAttributes([.creationDate: stored.addingTimeInterval(0.125)], ofItemAtPath: substitute.path)
        guard rename(substitute.path, legacyFile.path) == 0 else { throw CheckError.failure("replace legacy manual file") }
        let migrated = PlayerStore(libraryURL: legacyState)
        defer { migrated.shutdown() }
        try await until("subsecond replacement of legacy bookmarked item resets watched flag") {
            migrated.items.count == 1 && migrated.items[0].id != legacyID && !migrated.items[0].watched && migrated.items[0].position == 0
        }
        // Play immediately after launch, while the manual monitor can still be scanning.
        let media = try movie("restored-original")
        let subtitles = directory.appendingPathComponent("restored-original.srt")
        try Data("1\n00:00:00,000 --> 00:00:03,000\nHello\n".utf8).write(to: subtitles)
        guard let mediaBookmark = FileAccess.makeBookmark(media), let captionsBookmark = FileAccess.makeBookmark(subtitles) else {
            throw CheckError.failure("create bookmarks for the closed-app rename")
        }
        let restoredID = UUID(), restoredState = root.appendingPathComponent("restored-access.json")
        let saved = SavedItem(fileID: ManualFileMonitor.identity(at: media), id: restoredID, url: media, bookmark: mediaBookmark,
                              position: 33, audioIndex: nil, wantsRemux: false,
                              externalSubtitle: SubtitleAttachment(url: subtitles, bookmark: captionsBookmark), subtitlesEnabled: true)
        let savedLibrary = LibraryState(items: [saved], selection: restoredID, deviceDescriptionURL: nil, deviceID: nil, autoNext: false)
        try JSONEncoder().encode(savedLibrary).write(to: restoredState)
        let newMedia = directory.appendingPathComponent("restored-renamed.mp4")
        let newCaptions = directory.appendingPathComponent("restored-renamed.srt")
        try fm.moveItem(at: media, to: newMedia)
        try fm.moveItem(at: subtitles, to: newCaptions)
        let reopened = PlayerStore(libraryURL: restoredState)
        defer { reopened.shutdown() }
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        reopened.selectDevice(UPnP.receiver)
        reopened.play(restoredID)
        try await until("first playback resolves the renamed movie and captions") {
            reopened.phase == .playing && reopened.item(restoredID)?.url.standardizedFileURL == newMedia.standardizedFileURL &&
                MediaTools.subtitleRequests.last?.external?.standardizedFileURL == newCaptions.standardizedFileURL
        }
        try expect(reopened.position == 33, "first playback keeps the restored episode time")
        print("PASS first playback of media and captions renamed while LumaCast was closed")
        print("PASS manual history cleanup on unlink, rename, Trash, replacement, launch and volume mismatch")
    }

    private static func checkManualOverwrite(in root: URL) async throws {
        let fm = FileManager.default
        let directory = root.appendingPathComponent("manual-overwrite", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let a = directory.appendingPathComponent("A.mp4"), b = directory.appendingPathComponent("B.mp4")
        let path = directory.appendingPathComponent("library.json")
        try Data([0]).write(to: a)
        try Data([1]).write(to: b)
        let store = PlayerStore(libraryURL: path)
        defer { store.shutdown() }
        store.add([a, b])
        try await until("import two files to overwrite") { store.items.count == 2 && store.items.allSatisfy { $0.fileID != nil } }
        let source = store.items[0], destination = store.items[1]
        store.item(source.id)?.position = 49
        store.commitResume(for: destination.id)
        store.selection = destination.id
        try expect(rename(a.path, b.path) == 0, "atomically rename over the queued file")
        store.manualFileMonitor?.refresh()
        try await until("overwrite deduplicates watched paths") {
            store.items.count == 1 && store.item(source.id)?.url.standardizedFileURL == b.standardizedFileURL
        }
        try expect(store.selection == source.id && store.resumeItem(in: nil)?.id == source.id && store.item(source.id)?.position == 49,
                   "overwrite keeps the moved row's history and redirects selection and resume")

        let hardLink = directory.appendingPathComponent("Distinct path.mp4")
        try fm.linkItem(at: b, to: hardLink)
        store.add([hardLink])
        try await until("distinct hardlink path is imported independently") { store.items.count == 2 }
        store.shutdown()
        let first = PlayerStore(libraryURL: path)
        defer { first.shutdown() }
        try expect(first.items.map(\.id).contains(source.id) && first.items.count == 2 && first.resumeItem(in: nil)?.position == 49,
                   "retained file and independent hard link survive reopen")
        first.shutdown()

        // A manifest from an earlier version can contain two stable rows, so
        // neither row will necessarily receive another file-change notification.
        var old = try JSONDecoder().decode(LibraryState.self, from: Data(contentsOf: path))
        guard let record = old.items.first(where: { $0.id == source.id }) else { throw CheckError.failure("saved overwrite row") }
        let duplicate = UUID()
        old.items.append(SavedItem(fileID: record.fileID, modificationStamp: record.modificationStamp, id: duplicate,
                                   url: record.url, bookmark: record.bookmark, position: 0, audioIndex: nil, wantsRemux: false,
                                   externalSubtitle: nil, subtitlesEnabled: false))
        old.selection = duplicate
        old.savedSelections = [PlayerStore.rootQueue: duplicate]
        old.resumes = [PlayerStore.rootQueue: FolderResume(itemID: duplicate, seconds: 0)]
        try JSONEncoder().encode(old).write(to: path, options: .atomic)
        let reopened = PlayerStore(libraryURL: path)
        defer { reopened.shutdown() }
        try expect(reopened.items.count == 2 && reopened.item(duplicate) == nil && reopened.selection == source.id &&
                   reopened.resumeItem(in: nil)?.id == source.id && reopened.resumeItem(in: nil)?.position == 49,
                   "an existing duplicate is repaired without dropping different paths or the richer history")
        print("PASS manual overwrite and restored duplicates preserve history and distinct hardlink paths")
    }
}
