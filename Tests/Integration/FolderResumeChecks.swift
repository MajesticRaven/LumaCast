import Darwin
import Foundation

extension SessionChecks {
    private static func checkFinderOpen(in root: URL) async throws {
        let store = PlayerStore(libraryURL: root.appendingPathComponent("finder-open.json"))
        defer { store.shutdown() }
        let disk = root.appendingPathComponent("finder-series")
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: true)
        let a = disk.appendingPathComponent("E020.mp4")
        let b = root.appendingPathComponent("another-show.mp4")
        let fresh = root.appendingPathComponent("new-film.mp4")
        for url in [a, b, fresh] { try Data([0]).write(to: url) }
        guard let show = store.linkFolder(at: disk) else { throw CheckError.failure("link Finder show") }
        try await until("linked file present") { store.items.count == 1 }
        let original = store.items[0].id
        store.item(original)?.position = 323
        store.commitResume(for: original)
        let other = store.createFolder(named: "Other")
        store.add([b])
        try await until("other manual queue populated") { store.items.count == 1 }
        store.openFilesFromFinder([a])
        try expect(store.selectedFolderID == show && store.selection == original && store.selectedItem?.position == 323,
                   "Finder reveals the original folder and persisted title time")
        store.selectFolder(other)
        store.openFilesFromFinder([fresh, a])
        try await until("Finder selects the newly imported movie") { store.selectedItem?.url == fresh }
        try expect(store.items.count == 2 && store.items.allSatisfy { $0.url != a } && store.resumeItem(in: show)?.position == 323,
                   "multi-file open does not duplicate a known external episode")
        // The first Finder request can finish after a newer request has been issued.
        // Neither an old success nor an old failure should replace the new user's choice.
        let empty = store.createFolder(named: "Concurrent Finder opens")!
        let newest = UUID(), stale = UUID()
        store.latestFinderOpen = newest
        store.add([b], in: empty, selectForFinder: stale)
        try await until("obsolete Finder import completed") { store.imports.isEmpty }
        try expect(store.items.count == 1 && store.selection == nil, "stale import cannot claim selection in an empty folder")
        store.add([b, fresh], in: empty, selectForFinder: newest)
        try await until("overlapping Finder import completed") { store.imports.isEmpty }
        try expect(store.items.count == 2 && store.selectedItem?.url == b, "select first requested file even if already imported")
        store.message = "Current status"
        store.add([root.appendingPathComponent("missing.txt")], in: empty, selectForFinder: stale)
        try await until("obsolete empty import completed") { store.imports.isEmpty }
        try expect(store.message == "Current status", "obsolete import must not replace the current status")
        let originalID = store.selection!
        let replacement = root.appendingPathComponent("finder-restored.mp4")
        try Data([0]).write(to: replacement)
        store.selectFolder(other)
        store.relink(originalID, to: replacement, in: empty)
        try expect(store.item(originalID)?.url == replacement && store.selectedFolderID == other,
                   "relink updates the original collection when the panel outlives a folder switch")
        store.moveItem(originalID, toFolder: other)
        store.relink(originalID, to: a, in: empty)
        try expect(store.item(originalID)?.url == replacement, "a stale panel cannot relink an entry moved to another queue")
        print("PASS Finder opens existing shows with their bookmark and selects new imports")
    }

    static func checkCommonFolderTracks(in root: URL) async throws {
        let library = root.appendingPathComponent("common-tracks.json")
        let folder = root.appendingPathComponent("common-track-fixtures", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let urls = (1...3).map { folder.appendingPathComponent("common-tracks-\($0).mkv") }
        func track(_ index: Int, _ language: String, _ title: String, roles: [SubtitleRole]? = nil) -> MediaTrack {
            MediaTrack(index: index, language: language, title: title, codec: "aac", subtitleRoles: roles)
        }
        let first = urls[0].lastPathComponent, second = urls[1].lastPathComponent, third = urls[2].lastPathComponent
        let tvShows = track(4, "rus", "MVO [TVShows]")
        let clean = track(2, "rus", "MVO [HDrezka]")
        let adults = track(3, "rus", "MVO [HDrezka] 18+")
        let sdh = track(8, "eng", "", roles: [.hearingImpaired])
        MediaTools.audioByFilename[first] = [tvShows, clean, adults, track(5, "rus", "Кубик в Кубе"), track(6, "rus", "Дубль")]
        MediaTools.audioByFilename[second] = [track(2, "ru", "MVO HDrezka 18+"), track(3, "rus", "Дубль"),
            track(5, "rus", "Дубль"), track(6, "ru", "MVO   TVShows"), track(9, "ru", "MVO HDrezka")]
        MediaTools.audioByFilename[third] = [track(1, "rus", "MVO HDrezka")]
        MediaTools.subtitleTracksByFile[first] = [track(7, "eng", ""), sdh, track(9, "rus", "Forced", roles: [.forced])]
        MediaTools.subtitleTracksByFile[second] = [track(10, "en", "", roles: [.hearingImpaired]), track(11, "en", "")]
        for url in urls.prefix(2) { try Data([0]).write(to: url) }
        let store = PlayerStore(libraryURL: library)
        defer {
            store.shutdown()
            for url in urls {
                MediaTools.audioByFilename[url.lastPathComponent] = nil
                MediaTools.subtitleTracksByFile[url.lastPathComponent] = nil
            }
        }
        guard let queue = store.linkFolder(at: folder) else { throw CheckError.failure("link track fixtures") }
        try await until("import track fixtures") { store.items.count == 2 }
        let ids = store.items.map(\.id)
        let common = try await store.commonTracks(in: queue, ids: ids)
        try expect(common.audio.map(FolderTrack.init) == [tvShows, clean, adults].map(FolderTrack.init),
                   "exclude missing and ambiguous dubs, distinguish the two HDrezka tracks and recognize TVShows without brackets")
        try expect(common.subtitles.count == 2 && common.subtitles.contains { FolderTrack($0) == FolderTrack(sdh) },
                   "exclude episode-only subtitles and distinguish English from English SDH")
        store.selectDevice(UPnP.receiver)
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        store.play(ids[0])
        try await until("start a fixture before choosing its dub") { store.phase == .playing }
        UPnP.actual.position = 37
        store.setFolderSettings(.init(audioTrack: FolderTrack(adults), subtitleTrack: FolderTrack(sdh)), in: queue)
        try await until("apply the folder's specific dub to the live episode") {
            store.hosted?.source.selectedAudioIndex == 3 && store.phase == .playing && store.confirmedPosition == 37
        }
        store.setSubtitlesEnabled(true, for: ids[1])
        store.play(ids[1])
        try await until("apply the same tracks by different stream indices") {
            store.currentID == ids[1] && store.hosted?.source.selectedAudioIndex == 2 && store.hosted?.source.subtitles.index == 10
        }
        store.selectSubtitleTrack(11, for: ids[1])
        try await until("the per-episode subtitle override wins") { store.hosted?.source.subtitles.index == 11 }

        try Data([0]).write(to: urls[2])
        store.refreshLinkedFolders()
        try await until("new episode appears") { store.items.count == 3 }
        let updated = try await store.commonTracks(in: queue, ids: store.items.map(\.id))
        try expect(updated.audio.map(FolderTrack.init) == [FolderTrack(clean)] && updated.subtitles.isEmpty,
                   "rescan after adding a file and hide choices absent in the new episode")
        let newID = store.items[2].id
        store.play(newID)
        try await until("episode without the chosen dub uses automatic audio") {
            store.currentID == newID && store.phase == .playing && store.hosted?.source.selectedAudioIndex == nil
        }
        store.shutdown()
        let reopened = PlayerStore(libraryURL: library)
        defer { reopened.shutdown() }
        try expect(reopened.folderPlaybackSettings[queue]?.audioTrack == FolderTrack(adults)
                   && reopened.folderPlaybackSettings[queue]?.subtitleTrack == FolderTrack(sdh),
                   "store exact folder choices across restarts even when a new episode lacks the track")
        print("PASS common folder dubs and subtitles, distinct roles, reordered tracks, live switch, new episodes and persistence")
    }

    static func checkFolderPlaybackSettings(in root: URL) async throws {
        try await checkFinderOpen(in: root)
        try checkUnversionedPreferences(in: root)
        let library = root.appendingPathComponent("folder-settings.json")
        let disk = root.appendingPathComponent("settings-season", isDirectory: true)
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: true)
        let urls = ["prefs-01.mp4", "prefs-02.mp4", "prefs-03.mp4"].map { disk.appendingPathComponent($0) }
        func audio(_ i: Int, _ code: String) -> MediaTrack { MediaTrack(index: i, language: code, title: code, codec: "aac") }
        for url in urls.prefix(2) { try Data([0]).write(to: url) }
        MediaTools.audioByFilename = [urls[0].lastPathComponent: [audio(1, "eng"), audio(4, "ger")],
                                     urls[1].lastPathComponent: [audio(6, "deu"), audio(2, "eng")],
                                     urls[2].lastPathComponent: [audio(2, "und")]]
        defer { MediaTools.audioByFilename = [:] }
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        let store = PlayerStore(libraryURL: library)
        defer { store.shutdown() }
        guard let season = store.linkFolder(at: disk) else { throw CheckError.failure("link folder for preferences") }
        try await until("first two linked episodes appear") { store.items.count == 2 }
        store.setFolderSettings(.init(audioLanguage: "de"), in: season)
        let ids = store.items.map(\.id)
        store.selectDevice(UPnP.receiver)
        for (index, track) in [4, 6].enumerated() {
            store.play(ids[index])
            try await until("the receiver gets the German track selected for each episode") {
                store.currentID == ids[index] && store.phase == .playing && store.hosted?.source.selectedAudioIndex == track
            }
        }
        store.selection = ids[1]
        store.setFolderSettings(.init(audioLanguage: "en"), in: season)
        store.selectAudio(2)
        try await until("explicit audio selection replaces the track already playing on the receiver") {
            store.phase == .playing && store.hosted?.source.selectedAudioIndex == 2
        }
        let commandsAfterSwitch = UPnP.commands
        store.selectAudio(nil, inheritFromFolder: true)
        try expect(store.loadingRequest == nil && UPnP.commands == commandsAfterSwitch, "same delivered language keeps the current stream")
        // The file did not exist when the folder preferences were configured.
        try Data([0]).write(to: urls[2])
        store.refreshLinkedFolders()
        try await until("new linked episode inherits settings") { store.items.count == 3 }
        let third = store.items[2]
        store.play(third.id)
        try await until("missing language falls back to automatic selection") {
            store.currentID == third.id && store.phase == .playing && store.hosted?.source.selectedAudioIndex == nil
        }
        store.stopPlayback()
        await store.commandTail?.value
        store.selection = ids[0]
        store.selectAudio(nil)
        store.shutdown()
        let restored = PlayerStore(libraryURL: library)
        defer { restored.shutdown() }
        guard let first = restored.item(ids[0]), let second = restored.item(ids[1]) else { throw CheckError.failure("restore episodes") }
        let tracks = MediaInfo(audioTracks: MediaTools.audioByFilename[urls[1].lastPathComponent]!)
        try expect(!first.inheritsFolderAudio && restored.audioIndex(for: first, info: tracks) == nil,
                   "explicit automatic audio survives restart")
        try expect(second.inheritsFolderAudio && restored.audioIndex(for: second, info: tracks) == 2,
                   "unmodified episodes follow persisted defaults")
        restored.selection = ids[0]
        restored.selectAudio(nil, inheritFromFolder: true)
        try expect(restored.audioIndex(for: restored.item(ids[0])!, info: tracks) == 2 && restored.item(ids[0])!.inheritsFolderAudio,
                   "file exceptions can be cleared")
        guard let manual = restored.createFolder(named: "Independent") else { throw CheckError.failure("manual folder") }
        restored.add([urls[0]])
        try await until("manual copy imported") { restored.items.count == 1 }
        try expect(restored.audioIndex(for: restored.items[0], info: tracks) == nil, "another folder is independent")
        restored.setFolderSettings(.init(audioLanguage: "de"), in: manual)
        try expect(restored.audioIndex(for: restored.items[0], info: tracks) == 6, "manual queues support defaults")
        print("PASS folder audio language, per-file stream indices, new episodes, fallback, manual queues and persistent overrides")
    }

    private static func checkUnversionedPreferences(in root: URL) throws {
        let db = root.appendingPathComponent("old-preferences.json"), backup = db.appendingPathExtension("backup")
        let main = UUID(), linked = UUID(), film = UUID(), transfer = UUID()
        let revision = UUID(), previous = UUID()
        let file = root.appendingPathComponent("old-preferences.mp4")
        try Data([0]).write(to: file)
        func oldManifest(_ revision: UUID, seconds: Int) -> [String: Any] {
            let old: [String: Any] = ["id": transfer.uuidString, "url": file.absoluteString, "position": 123, "fileID": "old-id",
                                      "upscaleTarget": "hd1080", "explicitOriginalQuality": false]
            return ["revision": revision.uuidString, "autoNext": false, "selectedFolderID": main.uuidString,
                    "folders": [["id": main.uuidString, "name": "Movies"],
                                ["id": linked.uuidString, "name": "Offline", "directoryURL": root.appendingPathComponent("detached").absoluteString]],
                    "items": [["id": film.uuidString, "url": file.absoluteString, "position": seconds, "folderID": main.uuidString,
                               "audioIndex": 7, "subtitlesEnabled": true, "upscaleTarget": ["unexpected": 8], "explicitOriginalQuality": true]],
                    "resumes": [main.uuidString, ["itemID": film.uuidString, "seconds": seconds]],
                    "folderPlaybackSettings": [main.uuidString, ["audioLanguage": "de", "quality": ["legacy": 1]],
                                               linked.uuidString, ["quality": "uhd4K"]],
                    "recentLinkedMoves": [["source": linked.uuidString, "episode": old, "wasResume": true,
                                           "date": Date().timeIntervalSinceReferenceDate]]]
        }
        for (url, rev, seconds) in [(db, revision, 61), (backup, previous, 27)] {
            try JSONSerialization.data(withJSONObject: oldManifest(rev, seconds: seconds)).write(to: url)
        }
        let checkpoint: [String: Any] = ["revision": revision.uuidString, "folderID": main.uuidString,
                                         "itemID": film.uuidString, "seconds": 74]
        try JSONSerialization.data(withJSONObject: checkpoint).write(to: db.appendingPathExtension("position"))
        let store = PlayerStore(libraryURL: db)
        defer { store.shutdown() }
        store.persistence.finishWrites()
        try expect(store.resumeItem(in: main)?.position == 74 && store.item(film)?.audioIndex == 7 &&
                   store.item(film)?.subtitlesEnabled == true && store.folderPlaybackSettings[main]?.audioLanguage == "de" &&
                   store.folderPlaybackSettings[linked] == nil && store.selectedFolderID == main && store.preferences.nextEpisode == .stop,
                   "old preferences leave the active folder, clock, subtitles and sound intact")
        for (url, rev, seconds) in [(db, revision, 61.0), (backup, previous, 27.0)] {
            let data = try Data(contentsOf: url)
            let saved = try JSONDecoder().decode(LibraryState.self, from: data)
            let json = String(decoding: data, as: UTF8.self)
            try expect(saved.revision == rev && saved.items.first?.position == seconds && saved.resumes?[main]?.itemID == film &&
                       saved.recentLinkedMoves?.first?.episode.id == transfer && saved.folderPlaybackSettings?.count == 1 &&
                       ["\"quality\"", "\"upscaleTarget\"", "\"explicitOriginalQuality\""].allSatisfy { !json.contains($0) },
                       "migrate both independent revisions including nested move records")
        }
    }

    private static func checkLibraryRecovery(in root: URL) async throws {
        let fm = FileManager.default
        let directory = root.appendingPathComponent("recovery")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let state = directory.appendingPathComponent("queue.json")
        let invalid = Data("{broken".utf8)
        let first = PlayerStore(libraryURL: state)
        let folder = first.createFolder(named: "Original")
        first.persist()
        first.persistence.finishWrites()
        _ = first.createFolder(named: "Latest")
        first.shutdown()
        try invalid.write(to: state)
        let recovered = PlayerStore(libraryURL: state)
        try expect(recovered.folders.first?.id == folder && recovered.message.contains("резервной копии"),
                   "restore a valid backup when the primary is damaged")
        recovered.shutdown()
        let archives = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let archive = archives.first { $0.lastPathComponent.hasPrefix("queue.json.damaged-") }
        guard let archive else { throw CheckError.failure("damaged manifest was not preserved") }
        let damaged = try Data(contentsOf: archive)
        try expect(damaged == invalid, "preserve damaged bytes for recovery")
        let readonly = directory.appendingPathComponent("readonly.json")
        try invalid.write(to: readonly)
        try fm.copyItem(at: state, to: readonly.appendingPathExtension("backup"))
        try fm.createDirectory(at: readonly.appendingPathExtension("lock"), withIntermediateDirectories: false)
        let reader = PlayerStore(libraryURL: readonly)
        try expect(!reader.persistence.canSave && reader.folders.first?.id == folder,
                   "read-only fallback recovers a valid backup without owning the writer lock")
        reader.shutdown()
        let untouched = try Data(contentsOf: readonly)
        try expect(untouched == invalid, "read-only recovery cannot replace the primary file")
        let reopened = PlayerStore(libraryURL: state)
        try expect(reopened.folders.first?.id == folder && reopened.message.isEmpty, "repair the primary after recovery")
        reopened.shutdown()
        // A 1.8.2 library has no backup yet. One broken time or row must not erase the others.
        let legacy = directory.appendingPathComponent("legacy.json")
        let show = UUID(), twenty = UUID(), next = UUID()
        let episodes: [[String: Any]] = [
            ["id": twenty.uuidString, "folderID": show.uuidString, "url": directory.appendingPathComponent("20.mp4").absoluteString, "position": "broken"],
            ["id": next.uuidString, "folderID": show.uuidString, "url": directory.appendingPathComponent("21.mp4").absoluteString, "position": 123.5],
            ["id": "broken", "url": false, "position": -1]
        ]
        let document: [String: Any] = ["folders": [["id": show.uuidString, "name": "Series"]], "items": episodes,
            "selectedFolderID": show.uuidString, "savedSelections": [show.uuidString, next.uuidString], "autoNext": true]
        let legacyBytes = try JSONSerialization.data(withJSONObject: document)
        try legacyBytes.write(to: legacy)
        let partial = PlayerStore(libraryURL: legacy)
        try expect(partial.items.map(\.id) == [twenty, next] && partial.items.map(\.position) == [0, 123.5] &&
                   partial.selection == next && partial.folders.first?.id == show, "repair a single bad time in a pre-backup library")
        partial.shutdown()
        // Prefer newer valid edits in the primary, using an older time only for the broken episode.
        let backed = directory.appendingPathComponent("with-backup.json")
        var oldDocument = document
        var oldEpisodes = Array(episodes.prefix(2))
        oldEpisodes[0]["position"] = 64
        oldEpisodes[1]["position"] = 10
        oldDocument["items"] = oldEpisodes
        try JSONSerialization.data(withJSONObject: oldDocument).write(to: backed.appendingPathExtension("backup"))
        try legacyBytes.write(to: backed)
        let mixed = PlayerStore(libraryURL: backed)
        try expect(mixed.items.map(\.position) == [64, 123.5], "repair just the bad field using the matching backup row")
        mixed.shutdown()
        // A damaged bookmark gets its own primary row's time first, then its own backup.
        let badResume = directory.appendingPathComponent("damaged-resume.json")
        oldDocument["resumes"] = [show.uuidString, ["itemID": next.uuidString, "seconds": 80]]
        let goodBackup = try JSONSerialization.data(withJSONObject: oldDocument)
        var newer = oldDocument
        newer["resumes"] = [show.uuidString, ["itemID": next.uuidString, "seconds": "invalid"]]
        for (position, expected) in [(323 as Any, 323.0), ("invalid" as Any, 80.0)] {
            var rows = oldEpisodes
            rows[1]["position"] = position
            newer["items"] = rows
            try goodBackup.write(to: badResume.appendingPathExtension("backup"))
            try JSONSerialization.data(withJSONObject: newer).write(to: badResume)
            let recovered = PlayerStore(libraryURL: badResume)
            try expect(recovered.resumeItem(in: show)?.id == next && recovered.resumeItem(in: show)?.position == expected,
                       "restore the folder bookmark without replacing valid edits by older backup times")
            recovered.shutdown()
        }
        let old = QueueItem(id: UUID(), url: directory.appendingPathComponent("E20.mp4"), info: nil,
                            position: 888, subtitleIndex: 3, fileID: "11:32:123:45", modificationStamp: "10:20:0:30:0", audioIndex: 2)
        let new = SeriesDirectoryEntry(url: old.url, fileID: "stable-volume:32:123:45", modificationStamp: "10:20:0")
        let migration = SeriesReconciliation(previous: [old], snapshot: SeriesDirectorySnapshot(files: [new]), seeds: [:], preferredSeed: nil)
        try expect(migration?.rows.first?.id == old.id && migration?.rows.first?.position == 888 &&
                   migration?.rows.first?.subtitleIndex == 3 && migration?.rows.first?.audioIndex == 2 && migration?.invalidated.isEmpty == true,
                   "migrate legacy volume identity and ctime without losing progress or the selected subtitle")
        let rewritten = SeriesDirectoryEntry(url: old.url, fileID: old.fileID, modificationStamp: "11:99:0")
        let revision = SeriesReconciliation(previous: [old], snapshot: .init(files: [rewritten]), seeds: [:], preferredSeed: nil)
        try expect(revision?.rows.first?.id == old.id && revision?.rows.first?.subtitleIndex == nil && revision?.rows.first?.audioIndex == nil,
                   "new contents at the same inode discard a track index from the old video")
        print("PASS backup recovery preserves the damaged manifest and migrates watched episodes across volume identifiers")
    }

    private static func checkLinkedResumeAfterImportAndReplacement(in root: URL) async throws {
        let db = root.appendingPathComponent("seeded-resume.json")
        let disk = root.appendingPathComponent("seeded-show", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: disk, withIntermediateDirectories: true)
        let nineteen = disk.appendingPathComponent("E019.mp4"), twenty = disk.appendingPathComponent("E020.mp4")
        for file in [nineteen, twenty] { try Data([0]).write(to: file) }
        let initial = PlayerStore(libraryURL: db)
        let manual = initial.createFolder(named: "Manual")!
        initial.add([nineteen, twenty])
        try await until("two manual seed files") { initial.items.count == 2 }
        let watchedID = initial.items[1].id
        if let index = initial.index(watchedID) { initial[index].subtitleIndex = 6 }
        initial.item(watchedID)?.position = 323
        initial.commitResume(for: watchedID)
        initial.selection = initial.items[0].id
        let linked = initial.linkFolder(at: disk)!
        initial.shutdown() // Quit before the first directory scan returns.
        let store = PlayerStore(libraryURL: db)
        try await until("both linked episodes are scanned") { store.queues[linked]?.count == 2 }
        let seeded = store.resumeItem(in: linked)
        try expect(seeded?.title == "E020" && seeded?.id != watchedID && seeded?.position == 323 &&
                   store.selectedItem?.title == "E019", "copy actual viewing history separately from browsing selection")
        try expect(seeded?.subtitleIndex == 6 && seeded?.subtitlesEnabled == false && store.item(watchedID)?.subtitleIndex == 6,
                   "restored manual and linked copies remember the track even with captions off")
        if let id = seeded?.id, let index = store.index(id) { store[index].subtitleIndex = 3 }
        try expect(store.item(watchedID)?.subtitleIndex == 6, "subtitle choices stay independent per folder")
        seeded?.position = 350
        try expect(store.resumeItem(in: manual)?.position == 323, "seeded histories retain independent clocks")
        store.shutdown()
        try fm.removeItem(at: twenty)
        for name in ["E022.mp4", "E021.mp4"] { try Data([1]).write(to: disk.appendingPathComponent(name)) }
        let updated = PlayerStore(libraryURL: db)
        try await until("replacement linked season loaded") { updated.queues[linked]?.count == 3 }
        try expect(updated.resumeItem(in: linked)?.title == "E021" && updated.resumeItem(in: linked)?.position == 0,
                   "prefer the next newly discovered episode over an earlier surviving unwatched episode")
        updated.shutdown()
        let relaunched = PlayerStore(libraryURL: db)
        try expect(relaunched.resumeItem(in: linked)?.title == "E021" && relaunched.resumeItem(in: linked)?.position == 0,
                   "episode chosen after replacement survives a second restart")
        let finished = relaunched.createFolder(named: "Finished")!
        relaunched.add([nineteen], in: finished)
        try await until("manual season ready to complete") { relaunched.queues[finished]?.count == 1 }
        _ = relaunched.completeEpisode(relaunched.queues[finished]![0].id)
        let staging = relaunched.createFolder(named: "Staging")!
        let nextFile = disk.appendingPathComponent("E021.mp4")
        relaunched.add([nextFile], in: staging)
        try await until("new manual episode ready to move") { relaunched.queues[staging]?.count == 1 }
        let imported = relaunched.queues[staging]![0]
        relaunched.moveItem(imported.id, toFolder: finished)
        try expect(relaunched.resumeItem(in: finished)?.id == imported.id,
                   "moving a new unwatched episode into a completed manual queue offers it for viewing")
        relaunched.shutdown()
        print("PASS independent manual-to-linked resume, offline removal with new episodes and durable next episode")
    }

    static func checkFolderResume(in root: URL) async throws {
        try await checkLibraryRecovery(in: root)
        try await checkLinkedResumeAfterImportAndReplacement(in: root)
        try await checkLinkedHistory(in: root)
        try await checkLinkedHistoryExpiry(in: root)
        let files = FileManager.default
        let directory = root.appendingPathComponent("folder-resume", isDirectory: true)
        func makeSeason(_ name: String) throws -> URL {
            let season = directory.appendingPathComponent(name, isDirectory: true)
            try files.createDirectory(at: season, withIntermediateDirectories: true)
            for number in 1...100 {
                try Data([0]).write(to: season.appendingPathComponent(String(format: "E%03d.mp4", number)))
            }
            return season
        }

        let manual = try makeSeason("manual"), linked = try makeSeason("linked")
        let state = directory.appendingPathComponent("queue.json")
        let checkpoint = state.appendingPathExtension("position")
        let copiedState = directory.appendingPathComponent("interrupted.json")
        let store = PlayerStore(libraryURL: state)
        defer { store.shutdown() }
        let previousDuration = MediaTools.probeDuration
        MediaTools.probeDuration = 1_800
        defer { MediaTools.probeDuration = previousDuration }
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 1_800, uri: nil)
        UPnP.online = true
        UPnP.refuseSeek = false

        guard let parent = store.createFolder(named: "Shows"),
              let a = store.createFolder(named: "A", parentID: parent),
              let b = store.linkFolder(at: linked) else { throw CheckError.failure("create resume folders") }
        store.add([manual], in: a)
        try await until("two 100-episode folders ready", seconds: 8) {
            store.queues[a]?.count == 100 && store.queues[b]?.count == 100
        }
        guard let aa = store.queues[a], let bb = store.queues[b] else { throw CheckError.failure("series missing") }
        let a20 = aa[19].id, a21 = aa[20].id, a70 = aa[69].id
        let b14 = bb[13].id, b99 = bb[98].id, b100 = bb[99].id
        try expect(store.resumeItem(in: a) == nil && store.resumeItem(in: b) == nil,
                   "merely importing a series does not create playback history")
        store.preferences.nextEpisode = .stop
        store.selectDevice(UPnP.receiver)
        store.play(b99)
        try await until("penultimate episode of B playing") { store.currentID == b99 && store.phase == .playing }
        UPnP.actual.position = 82
        try await until("B clock confirmed") { store.resumeItem(in: b)?.position == 82 }
        store.selectFolder(a)
        store.play(a20)
        try await until("twentieth episode of A playing") { store.currentID == a20 && store.phase == .playing }
        UPnP.actual.position = 323
        try await until("A remembers 05:23") { store.resumeItem(in: a)?.position == 323 }

        store.selection = a70
        store.selectFolder(b)
        store.selection = b14
        store.collapsedFolderIDs.insert(parent)
        let commands = UPnP.commands
        store.resumePlayback(in: a)
        await store.commandTail?.value
        try expect(UPnP.commands == commands && store.currentID == a20 && store.position == 323 &&
                   store.selection == b14 && store.selectedFolderID == b,
                   "resuming an already-playing episode preserves receiver time and the browsed row")
        try expect(store.resumeItem(in: b)?.id == b99 && store.resumeItem(in: b)?.position == 82,
                   "switching folders keeps B's independent history")

        // Copy a coherent on-disk snapshot while the first store is still playing.
        // Opening that copy emulates an interruption without running shutdown's final save.
        try await until("browse changes reached the full manifest") {
            guard let data = try? Data(contentsOf: state),
                  let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
            return (saved["selectedFolderID"] as? String) == b.uuidString &&
                (saved["collapsedFolderIDs"] as? [String])?.contains(parent.uuidString) == true
        }
        let manifest = try Data(contentsOf: state)
        let settledCopy = directory.appendingPathComponent("at-05-23.json")
        try manifest.write(to: settledCopy)
        let settled = PlayerStore(libraryURL: settledCopy)
        try expect(settled.resumeItem(in: a)?.id == a20 && settled.resumeItem(in: a)?.position == 323 &&
                   settled.resumeItem(in: b)?.id == b99 && settled.resumeItem(in: b)?.position == 82,
                   "reopening at 05:23 restores both shows")
        settled.shutdown()
        // Keep the mock receiver clock moving so it produces a normal periodic checkpoint.
        let clockStart = ProcessInfo.processInfo.systemUptime
        try await until("new clock checkpoint for the hidden series", seconds: 14) {
            if let data = try? Data(contentsOf: checkpoint),
               let sample = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               sample["itemID"] as? String == a20.uuidString, let seconds = sample["seconds"] as? Double,
               seconds > 323 { return true }
            UPnP.actual.position = 324 + floor(ProcessInfo.processInfo.systemUptime - clockStart)
            return false
        }
        let checkpointData = try Data(contentsOf: checkpoint)
        let sample = try JSONSerialization.jsonObject(with: checkpointData) as? [String: Any]
        guard let savedTime = sample?["seconds"] as? Double else { throw CheckError.failure("missing clock checkpoint") }
        try manifest.write(to: copiedState)
        try checkpointData.write(to: copiedState.appendingPathExtension("position"))
        store.shutdown()

        let invalidState = directory.appendingPathComponent("wrong-folder.json")
        try manifest.write(to: invalidState)
        var invalid = sample ?? [:]
        invalid["folderID"] = b.uuidString
        try JSONSerialization.data(withJSONObject: invalid).write(to: invalidState.appendingPathExtension("position"))
        let guarded = PlayerStore(libraryURL: invalidState)
        try expect(guarded.resumeItem(in: a)?.position == 323 && guarded.resumeItem(in: b)?.position == 82,
                   "checkpoint with the right revision but wrong series is ignored")
        guarded.shutdown()

        let staleState = directory.appendingPathComponent("stale-revision.json")
        try manifest.write(to: staleState)
        invalid["folderID"] = a.uuidString
        invalid["revision"] = UUID().uuidString
        try JSONSerialization.data(withJSONObject: invalid).write(to: staleState.appendingPathExtension("position"))
        let stale = PlayerStore(libraryURL: staleState)
        try expect(stale.resumeItem(in: a)?.position == 323, "checkpoint from a replaced manifest is ignored")
        stale.shutdown()

        guard var legacy = try JSONSerialization.jsonObject(with: manifest) as? [String: Any],
              var legacyRows = legacy["items"] as? [[String: Any]],
              let browsed = legacyRows.firstIndex(where: { $0["id"] as? String == a70.uuidString }) else {
            throw CheckError.failure("legacy migration fixture")
        }
        legacy.removeValue(forKey: "resumes")
        legacy.removeValue(forKey: "collapsedFolderIDs")
        legacyRows[browsed]["position"] = 17
        legacyRows.append(["id": UUID().uuidString, "url": aa[0].url.absoluteString, "position": 0])
        legacy["items"] = legacyRows
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        let legacyState = directory.appendingPathComponent("legacy.json")
        try legacyData.write(to: legacyState)
        let migrated = PlayerStore(libraryURL: legacyState)
        try expect(migrated.resumeItem(in: a)?.id == a70 && migrated.resumeItem(in: a)?.position == 17 &&
                   migrated.resumeItem(in: b)?.id == b99 && migrated.selection == b14 &&
                   migrated.resumeItem(in: nil) == nil,
                   "legacy migration prefers an in-progress selection and otherwise chooses a watched row")
        migrated.shutdown()
        let legacyInterrupted = directory.appendingPathComponent("legacy-interrupted.json")
        try legacyData.write(to: legacyInterrupted)
        var oldCheckpoint = sample ?? [:]
        oldCheckpoint.removeValue(forKey: "folderID")
        try JSONSerialization.data(withJSONObject: oldCheckpoint).write(to: legacyInterrupted.appendingPathExtension("position"))
        let oldLive = PlayerStore(libraryURL: legacyInterrupted)
        try expect(oldLive.resumeItem(in: a)?.id == a20 && oldLive.resumeItem(in: a)?.position == savedTime &&
                   oldLive.resumeItem(in: b)?.id == b99, "valid legacy clock takes precedence only in its own folder")
        oldLive.shutdown()

        let reopened = PlayerStore(libraryURL: copiedState)
        defer { reopened.shutdown() }
        let beforeRelaunch = UPnP.commands
        try await until("saved receiver rediscovered") { reopened.device?.id == UPnP.receiver.id }
        try expect(reopened.currentID == nil && UPnP.commands == beforeRelaunch &&
                   reopened.selectedFolderID == b && reopened.selection == b14 &&
                   reopened.collapsedFolderIDs.contains(parent), "restore browsing and collapse without autoplay")
        try expect(reopened.resumeItem(in: a)?.id == a20 && reopened.resumeItem(in: a)?.position == savedTime &&
                   reopened.resumeItem(in: b)?.id == b99 && reopened.resumeItem(in: b)?.position == 82,
                   "checkpoint recovers the hidden playing folder independently of the visible series")
        reopened.selectFolder(a)
        try expect(reopened.selection == a70 && reopened.resumeItem(in: a)?.id == a20,
                   "browsing episode 70 preserves the resume target on episode 20")

        UPnP.actual = RendererStatus(state: "PLAYING", position: 30, duration: 600,
                                     uri: URL(string: "http://127.0.0.1/external-program"))
        reopened.resumePlayback(in: a)
        try await until("resume prompts for occupied receiver") { reopened.requiresTakeover }
        reopened.confirmTakeover(false)
        try expect(UPnP.commands == beforeRelaunch && reopened.resumeItem(in: a)?.position == savedTime,
                   "declining takeover preserves foreign playback and bookmark")
        reopened.resumePlayback(in: a)
        try await until("repeat resume can be confirmed") { reopened.requiresTakeover }
        reopened.confirmTakeover(true)
        try await until("resume loads and seeks A to its checkpoint") {
            reopened.currentID == a20 && reopened.phase == .playing && UPnP.actual.position == savedTime
        }
        try expect(reopened.selection == a70 && UPnP.commands.dropFirst(beforeRelaunch.count).contains("seek"),
                   "confirmed resume seeks the watched episode and preserves the row being browsed")
        reopened.togglePause()
        try await until("owned session paused") { reopened.phase == .paused }
        let beforeContinue = UPnP.commands.count
        reopened.resumePlayback(in: a)
        try await until("continue the same owned stream") { reopened.phase == .playing }
        try expect(Array(UPnP.commands.dropFirst(beforeContinue)) == ["play"], "resume from pause keeps the existing URI")

        guard let moved = reopened.createFolder(named: "Moved") else { throw CheckError.failure("create destination") }
        reopened.moveItem(a20, toFolder: moved)
        try expect(reopened.resumeItem(in: moved)?.id == a20 && reopened.resumeItem(in: a)?.id == a21 &&
                   reopened.resumeItem(in: b)?.id == b99, "moving an active episode transfers its history and repairs the source")
        reopened.remove([a20])
        try expect(reopened.resumeItem(in: moved) == nil && files.fileExists(atPath: aa[19].url.path),
                   "removing the last entry clears its resume without deleting the video")
        await reopened.commandTail?.value

        let renamed = linked.appendingPathComponent("E099-renamed.mp4")
        try files.moveItem(at: bb[98].url, to: renamed)
        try await until("renamed linked bookmark keeps identity") {
            reopened.resumeItem(in: b)?.url.lastPathComponent == renamed.lastPathComponent
        }
        // Moving the directory itself now follows its bookmark. Make the real directory
        // unreadable instead to simulate a volume that cannot currently be enumerated.
        if geteuid() != 0 {
            try files.setAttributes([.posixPermissions: 0], ofItemAtPath: linked.path)
            defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: linked.path) }
            reopened.refreshLinkedFolders()
            try await until("linked series unavailable", seconds: 8) { reopened.folderUnavailable(b) }
            let beforeOffline = UPnP.commands
            reopened.resumePlayback(in: b)
            await reopened.commandTail?.value
            try expect(UPnP.commands == beforeOffline && reopened.resumeItem(in: b)?.id == b99 &&
                       reopened.resumeItem(in: b)?.position == 82, "offline series preserves resume without sending commands")
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: linked.path)
            reopened.refreshLinkedFolders()
            try await until("linked series returns", seconds: 8) { !reopened.folderUnavailable(b) }
        }

        reopened.selectFolder(b)
        reopened.resumePlayback(in: b)
        try await until("linked episode resumes after remount") {
            reopened.currentID == b99 && reopened.phase == .playing && UPnP.actual.position == 82
        }
        func finishEpisode(_ id: UUID) async throws {
            UPnP.actual.position = 1_799
            try await until("penultimate second recorded") { reopened.currentID == id && reopened.position == 1_799 }
            UPnP.actual.state = "STOPPED"
            UPnP.actual.position = 1_800
            UPnP.actual.duration = 1_800
            try await until("confirmed end with auto-next off") { reopened.phase == .ended }
        }
        try await finishEpisode(b99)
        try expect(reopened.item(b99)?.watched == true && reopened.displayedPlaybackID == nil && !reopened.canSeek,
                   "finished title is watched and no longer advertised as live or seekable")
        try expect(reopened.resumeItem(in: b)?.id == b100 && reopened.selection == b14,
                   "EOF suggests the next episode while preserving the separately browsed row")
        reopened.resumePlayback(in: b)
        try await until("last episode plays") { reopened.currentID == b100 && reopened.phase == .playing }
        try await finishEpisode(b100)
        try expect(reopened.resumeItem(in: b) == nil && reopened.resumeItem(in: a)?.id == a21,
                   "the final episode completes only its own series")
        reopened.shutdown()
        let final = PlayerStore(libraryURL: copiedState)
        defer { final.shutdown() }
        try expect(final.resumeItem(in: b) == nil && final.resumeItem(in: a)?.id == a21,
                   "completed series stays complete across relaunch")
        try expect(final.item(b100)?.watched == true && final.item(b14)?.watched == false, "watched flag is per file and durable")
        // The final episode can disappear from disk before a new weekly episode arrives.
        try files.removeItem(at: bb[99].url)
        final.refreshLinkedFolders()
        try await until("last completed file removed") { final.item(b100) == nil }
        try Data([1]).write(to: linked.appendingPathComponent("E101.mp4"))
        final.refreshLinkedFolders()
        try await until("new weekly episode offered after relaunch") { final.resumeItem(in: b)?.title == "E101" }
        try expect(final.hosted == nil && final.resumeItem(in: a)?.id == a21, "new arrival cannot start playback or change another series")
        print("PASS two 100-episode series, independent browsing, playback checkpoints, takeover, move, remount and series completion")
    }
}

extension SessionChecks {
    static func checkLinkedHistory(in root: URL) async throws {
        let fm = FileManager.default
        let suite = root.appendingPathComponent("linked-history")
        let series = suite.appendingPathComponent("series")
        let first = series.appendingPathComponent("S1")
        let second = series.appendingPathComponent("S2")
        for url in [first, second] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        for n in 1...100 {
            try Data([UInt8(n)]).write(to: (n <= 50 ? first : second).appendingPathComponent(String(format: "E%03d.mp4", n)))
        }
        let store = PlayerStore(libraryURL: suite.appendingPathComponent("library.json"))
        defer { store.shutdown() }
        guard let show = store.linkFolder(at: series) else { throw CheckError.failure("link full series") }
        try await until("100 episodes") { store.queues[show]?.count == 100 }
        let all = store.queues[show]!
        let current = all[74]
        store.item(current.id)?.position = 621
        store.commitResume(for: current.id)
        store.locateLinkedFolder(show, at: first)
        try await until("partial relocation asks") { store.relocationQuestion != nil }
        let question = store.relocationQuestion!
        try expect(question.missing.count == 50 && question.lostResume == current.id && question.message.contains("10:21") &&
                   store.queues[show]?.count == 100 && store.resumeItem(in: show)?.position == 621,
                   "preview quantifies missing episodes and protects the current bookmark")
        store.answerRelocation(question, accept: false)
        try expect(store.selectedFolder?.directoryURL?.lastPathComponent == series.lastPathComponent &&
                   store.resumeItem(in: show)?.id == current.id, "cancelling keeps the original series")
        store.setWatched(true, for: all[75].id)
        store.setWatched(true, for: current.id)
        try expect(store.resumeItem(in: show)?.id == all[76].id, "marking the current episode skips already watched successors")
        store.locateLinkedFolder(show, at: first)
        try await until("repeat relocation asks") { store.relocationQuestion != nil }
        let approved = store.relocationQuestion!
        store.answerRelocation(approved, accept: true)
        try await until("approved relocation commits") { store.queues[show]?.count == 50 }
        try expect(fm.fileExists(atPath: current.url.path), "confirmed library relocation preserves the original files")

        for order in ["source-first", "destination-first", "play-at-destination"] {
            let destinationFirst = order != "source-first"
            let area = suite.appendingPathComponent(order)
            let source = area.appendingPathComponent("inbox")
            let destination = area.appendingPathComponent("archive")
            for folder in [source, destination] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
            let old = source.appendingPathComponent("E020.mp4")
            let new = destination.appendingPathComponent("E020.mp4")
            let other = destination.appendingPathComponent("E001.mp4")
            try Data([1]).write(to: old)
            try Data([2]).write(to: other)
            let db = area.appendingPathComponent("library.json")
            let model = PlayerStore(libraryURL: db)
            let a = model.linkFolder(at: source)!, b = model.linkFolder(at: destination)!
            try await until("both linked queues primed") { model.queues[a]?.count == 1 && model.queues[b]?.count == 1 }
            for monitor in model.monitors.values { monitor.stop() }
            let moved = model.queues[a]![0], resident = model.queues[b]![0]
            if let i = model.index(moved.id) {
                model[i].bookmark = FileAccess.makeBookmark(old)
                model[i].subtitleIndex = 7
            }
            model.selectFolder(a)
            model.selection = moved.id
            model.selectAudio(nil)
            model.item(moved.id)?.position = 432
            model.commitResume(for: moved.id)
            if destinationFirst {
                model.item(resident.id)?.position = 65
                model.commitResume(for: resident.id)
            }
            try fm.moveItem(at: old, to: new)
            func entry(_ row: QueueItem, _ url: URL) -> SeriesDirectoryEntry {
                SeriesDirectoryEntry(url: url, fileID: row.fileID, modificationStamp: row.modificationStamp!)
            }
            let discovered = SeriesDirectorySnapshot(files: [entry(resident, resident.url), entry(moved, new)])
            if destinationFirst { model.reconcile(discovered, in: b, seedFrom: nil, relocation: nil) }
            else { model.reconcile(SeriesDirectorySnapshot(files: []), in: a, seedFrom: nil, relocation: nil) }
            if order == "play-at-destination" {
                guard let arrivedID = model.queues[b]?.first(where: { $0.url == new })?.id else {
                    throw CheckError.failure("missing provisional destination row")
                }
                UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
                model.selectDevice(UPnP.receiver)
                model.play(arrivedID)
                try await until("destination playback accepted") { model.currentID == arrivedID && model.phase == .playing }
                UPnP.actual.position = 19
                try await until("destination playback advances") { model.position == 19 }
                model.reconcile(SeriesDirectorySnapshot(files: []), in: a, seedFrom: nil, relocation: nil)
                try expect(model.activeItem?.id == arrivedID && model.resumeItem(in: b)?.id == arrivedID,
                           "late source removal must preserve active destination identity")
                model.shutdown()
                let restored = PlayerStore(libraryURL: db)
                defer { restored.shutdown() }
                try expect(restored.resumeItem(in: b)?.position == 19 && restored.item(moved.id) == nil,
                           "newer destination progress survives restart")
                continue
            }
            model.shutdown()
            // Quit between the two events. The new process scans both directories independently.
            let again = PlayerStore(libraryURL: db)
            try await until("move survives event ordering and restart") {
                (again.queues[a] ?? []).isEmpty && again.queues[b]?.contains { $0.id == moved.id } == true
            }
            try expect(again.item(moved.id)?.position == 432 && again.item(moved.id)?.explicitAutomaticAudio == true &&
                       again.item(moved.id)?.subtitleIndex == 7 &&
                       again.resumeItem(in: b)?.id == (destinationFirst ? resident.id : moved.id),
                       "preserve the episode UUID, timeline, overrides and independent destination history")
            again.shutdown()
        }
        let liveRoot = suite.appendingPathComponent("live")
        let inbox = liveRoot.appendingPathComponent("inbox"), tv = liveRoot.appendingPathComponent("tv")
        for url in [inbox, tv] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        let liveFile = inbox.appendingPathComponent("E12.mp4")
        try Data([0]).write(to: liveFile)
        let live = PlayerStore(libraryURL: liveRoot.appendingPathComponent("library.json"))
        defer { live.shutdown() }
        let from = live.linkFolder(at: inbox)!, to = live.linkFolder(at: tv)!
        try await until("live source ready") { live.queues[from]?.count == 1 }
        let id = live.queues[from]![0].id
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        live.selectDevice(UPnP.receiver)
        live.play(id)
        try await until("live move is playing") { live.currentID == id && live.phase == .playing }
        UPnP.actual.position = 27
        try await until("confirmed live move time") { live.position == 27 }
        let commands = UPnP.commands
        let arrived = tv.appendingPathComponent("E12.mp4")
        try fm.moveItem(at: liveFile, to: arrived)
        try await until("active episode follows a Finder move") { live.folderForItem[id] == to }
        try expect(live.phase == .playing && live.currentID == id && live.item(id)?.position == 27 &&
                   UPnP.commands == commands && live.resumeItem(in: to)?.id == id, "an active Finder move keeps the open TV session")
        let hard = inbox.appendingPathComponent("hardlink.mp4")
        try fm.linkItem(at: arrived, to: hard)
        try await until("hard link remains a separate entry") {
            (live.queues[from]?.count ?? 0) == 1 && live.linkedMoves.arrivals[id] == nil
        }
        let copyID = live.queues[from]![0].id
        try expect(copyID != id && live.item(copyID)?.position == 0, "a second hard link must not steal the playing episode")
        let history = LinkedMoveHistory()
        let original = live.item(id)!
        history.add(LinkedMove(source: to, row: original, wasResume: true))
        var replacement = original
        replacement.url = hard
        replacement.modificationStamp = "999999:1:0"
        try expect(history.take(replacement, in: from, eligible: { _ in true }) == nil,
                   "an unrelated payload cannot acquire history even if the volume reuses its inode")
        history.stop()
        for monitor in live.monitors.values { monitor.stop() }
        UPnP.actual = RendererStatus(state: "PLAYING", position: 5, duration: 100, uri: URL(string: "http://other/film"))
        live.play(copyID)
        try await until("confirmation pending alongside original session") {
            live.pendingStart?.id == copyID && live.currentID == id
        }
        let empty = SeriesDirectorySnapshot(files: [])
        live.reconcile(empty, in: to, seedFrom: nil, relocation: nil)
        live.reconcile(empty, in: from, seedFrom: nil, relocation: nil)
        try await until("successive removals retire both original and pending sessions") {
            live.currentID == nil && live.hosted == nil && live.pendingStart == nil
        }
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        print("PASS partial relocation confirmation, watched resume and cross-folder moves in either event order across relaunch")
    }
}

extension SessionChecks {
    static func checkLinkedHistoryExpiry(in root: URL) async throws {
        let fm = FileManager.default
        let base = root.appendingPathComponent("history-expiry")
        let series = base.appendingPathComponent("Show"), neighbor = base.appendingPathComponent("Another")
        for url in [series, neighbor] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        let movie = series.appendingPathComponent("E100.mp4")
        let survivor = neighbor.appendingPathComponent("Survivor.mp4")
        for url in [movie, survivor] { try Data([1]).write(to: url) }
        let db = base.appendingPathComponent("queue.json"), backup = db.appendingPathExtension("backup")
        func state(_ path: URL) throws -> LibraryState { try JSONDecoder().decode(LibraryState.self, from: Data(contentsOf: path)) }
        let live = PlayerStore(libraryURL: db)
        let show = live.linkFolder(at: series)!, other = live.linkFolder(at: neighbor)!
        try await until("two monitored folders ready for trash cleanup") {
            live.queues[show]?.count == 1 && live.queues[other]?.count == 1
        }
        let deleted = live.queues[show]![0].id, kept = live.queues[other]![0].id
        live.setWatched(true, for: kept)
        live.completeEpisode(deleted)
        live.persist()
        live.persistence.finishWrites()
        let legacyRecovery = try Data(contentsOf: db)
        let checkpoint: [String: Any] = ["revision": try state(db).revision!.uuidString, "folderID": show.uuidString,
                                           "itemID": deleted.uuidString, "seconds": 23]
        try JSONSerialization.data(withJSONObject: checkpoint).write(to: db.appendingPathExtension("position"))
        try fm.removeItem(at: movie)
        live.refreshLinkedFolders()
        try await until("confirmed removal clears the live row") { live.item(deleted) == nil }
        live.shutdown()
        let legacyDB = base.appendingPathComponent("backup-only-root.json")
        var legacyPrimary = try state(db)
        legacyPrimary.recentLinkedMoves = nil
        legacyPrimary.completedSeries = nil
        try JSONEncoder().encode(legacyPrimary).write(to: legacyDB)
        try legacyRecovery.write(to: legacyDB.appendingPathExtension("backup"))
        for path in [db, backup] {
            let manifest = try state(path)
            try expect(manifest.items.allSatisfy { $0.id != deleted } && manifest.items.contains { $0.id == kept && $0.watched == true },
                       "both manifests remove the old row and preserve other watched history")
            try expect(manifest.completedSeries?[show]?.itemID == nil &&
                       manifest.completedSeries?[show]?.relativePath == "E100.mp4",
                       "the completion marker retains only relative ordering after removal")
            try expect(manifest.recentLinkedMoves?.contains { $0.episode.id == deleted } == true,
                       "a recent real move remains recoverable in the handoff window")
        }
        try expect(!fm.fileExists(atPath: db.appendingPathExtension("position").path), "old position checkpoint removed")
        // Simulate a quit just before the five-minute deadline, then two quick launches.
        let observed = Date().addingTimeInterval(-LinkedMoveHistory.lifetime + 4)
        for path in [db, backup] {
            var document = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as! [String: Any]
            var moves = document["recentLinkedMoves"] as! [[String: Any]]
            for i in moves.indices { moves[i]["date"] = observed.timeIntervalSinceReferenceDate }
            document["recentLinkedMoves"] = moves
            try JSONSerialization.data(withJSONObject: document).write(to: path, options: .atomic)
        }
        // A previous release may already have been closed far past the deadline.
        let coldDB = base.appendingPathComponent("expired-on-disk.json")
        for (old, next) in [(db, coldDB), (backup, coldDB.appendingPathExtension("backup"))] {
            var document = try JSONSerialization.jsonObject(with: Data(contentsOf: old)) as! [String: Any]
            var moves = document["recentLinkedMoves"] as! [[String: Any]]
            for i in moves.indices { moves[i]["date"] = Date.distantPast.timeIntervalSinceReferenceDate }
            document["recentLinkedMoves"] = moves
            try JSONSerialization.data(withJSONObject: document).write(to: next, options: .atomic)
        }
        let cold = PlayerStore(libraryURL: coldDB)
        try expect(cold.linkedMoves.snapshot() == nil, "expired transfers cannot re-enter memory on a cold launch")
        try await until("clean old primary and backup immediately after restart") {
            [coldDB, coldDB.appendingPathExtension("backup")].allSatisfy { path in
                guard let value = try? state(path) else { return false }
                return value.recentLinkedMoves?.isEmpty != false && value.items.contains { $0.id == kept && $0.watched == true }
            }
        }
        cold.shutdown()
        let first = PlayerStore(libraryURL: db)
        try expect(abs((first.linkedMoves.snapshot()?.first?.date ?? .distantPast).timeIntervalSince(observed)) < 0.001,
                   "relaunch keeps the original observation date")
        first.shutdown()
        let again = PlayerStore(libraryURL: db)
        defer { again.shutdown() }
        try await until("idle expiry purges both persisted histories", seconds: 7) {
            [db, backup].allSatisfy {
                guard let value = try? state($0) else { return false }
                return value.recentLinkedMoves?.contains { $0.episode.id == deleted } != true &&
                       value.items.contains { $0.id == kept && $0.watched == true }
            }
        }
        try Data([2]).write(to: series.appendingPathComponent("E101.mp4"))
        again.refreshLinkedFolders()
        try await until("next episode offered after orphan history expires") { again.resumeItem(in: show)?.title == "E101" }
        try expect(again.item(kept)?.watched == true && again.item(deleted) == nil, "other folders survive expiry and relaunch")
        again.shutdown()
        try fm.removeItem(at: series)
        let legacy = PlayerStore(libraryURL: legacyDB)
        defer { legacy.shutdown() }
        try await until("confirmed root deletion clears history present only in a legacy recovery copy") {
            guard legacy.folderUnavailable(show), legacy.queues[show]?.isEmpty == true,
                  let recovery = try? state(legacyDB.appendingPathExtension("backup")) else { return false }
            return !recovery.items.contains { $0.id == deleted } && recovery.items.contains { $0.id == kept && $0.watched == true }
        }
        let bounded = LinkedMoveHistory()
        var important = QueueItem(id: UUID(), url: movie, info: nil, position: 243, fileID: "valuable")
        important.watched = true
        bounded.add(LinkedMove(source: show, row: important, wasResume: true))
        for serial in 0..<4_300 {
            let row = QueueItem(id: UUID(), url: base.appendingPathComponent(String(serial)), info: nil,
                                position: 0, fileID: "other-" + String(serial))
            bounded.add(LinkedMove(source: show, row: row, wasResume: false))
        }
        let retained = bounded.snapshot() ?? []
        try expect(retained.count <= 4_096 && retained.contains { $0.episode.id == important.id },
                   "a mass deletion stays bounded and preserves recent viewing history preferentially")
        bounded.stop()
        print("PASS linked removal purges orphan records, checkpoint and recovery backup on the original deadline across relaunch")
    }
}
