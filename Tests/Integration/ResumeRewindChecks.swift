import Foundation

extension SessionChecks {
    static func checkResumeRewind(in root: URL) async throws {
        let database = root.appendingPathComponent("resume-rewind.json")
        let store = PlayerStore(libraryURL: database)
        let video = root.appendingPathComponent("rewind-episode.avi")
        try Data([0]).write(to: video)
        defer {
            store.shutdown()
            UPnP.refuseSeek = false
            UPnP.failNextDecoder = false
            MediaTools.failSlice = false
            FileServer.reachable = true
        }
        let folder = store.createFolder(named: "Resume rewind")!
        store.add([video])
        try await until("rewind fixture imported") { store.selectedItem?.info != nil }
        guard let episode = store.selectedItem else { throw CheckError.failure("missing rewind fixture") }
        let id = episode.id
        episode.position = 72
        store.commitResume(for: id)
        store.preferences.resumeRewind = .tenSeconds
        store.resumePlayback(in: folder)
        try expect(store.waitingStart?.id == id && episode.position == 72, "choosing the TV preserves the bookmark")
        store.selectDevice(UPnP.receiver)
        UPnP.actual = RendererStatus(state: "PLAYING", position: 36, duration: 100, uri: URL(string: "http://example.invalid/other"))
        store.play(id)
        try await until("ask before takeover for the saved episode") { store.requiresTakeover }
        store.preferences.resumeRewind = .fiveSeconds
        UPnP.failNextDecoder = true
        store.confirmTakeover(true)
        try await until("decoder retry keeps the original ten-second rewind") {
            store.phase == .playing && store.hosted?.isSamsungCompatibilityCopy == true && episode.position == 62
        }
        try expect(UPnP.actual.position == 62, "the receiver confirmed the adjusted bookmark")

        store.seek(46)
        try await until("manual seek remains exact") { episode.position == 46 }
        store.togglePause()
        try await until("pause before normal resume") { store.phase == .paused }
        let count = UPnP.commands.count
        store.resumePlayback(in: folder)
        try await until("resume a live pause") { store.phase == .playing }
        try expect(UPnP.commands.dropFirst(count) == ["play"] && UPnP.actual.position == 46,
                   "resuming an active pause does not rewind")
        UPnP.actual.position = 49
        store.playOriginal(id)
        try await until("change format at live receiver time") { store.phase == .playing && store.hosted?.source.forcedOriginal == true }
        try expect(episode.position == 49, "refreshing the live source preserves the latest clock")
        guard let film = store.hosted else { throw CheckError.failure("no source for recovery") }
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        store.startRecovery(film, ticket: store.invalidate())
        try await until("automatic reconnect restores actual clock") { store.phase == .playing && UPnP.actual.position == 49 }

        store.stopPlayback()
        await store.commandTail?.value
        UPnP.refuseSeek = true
        MediaTools.failSlice = true
        store.playOriginal(id)
        try await until("failed rewind offers restart from beginning") { store.canRestartFromBeginning }
        try expect(episode.position == 49 && store.confirmedPosition == 49, "an unconfirmed five-second rewind cannot change history")
        store.playOriginal(id)
        try await until("failed retry preserves bookmark again") { store.canRestartFromBeginning }
        try expect(episode.position == 49 && store.resumeItem(in: folder)?.position == 49,
                   "the receiver paused at zero cannot overwrite a failed resume")
        store.stopPlayback()
        await store.commandTail?.value
        store.shutdown()

        let reopened = PlayerStore(libraryURL: database)
        defer { reopened.shutdown() }
        try expect(reopened.resumeItem(in: folder)?.position == 49, "the original bookmark survives failed attempts and restart")
        reopened.selectDevice(UPnP.receiver)
        reopened.playOriginal(id)
        try await until("reopened bookmark still offers a restart") { reopened.canRestartFromBeginning }
        reopened.restartFromBeginning()
        try await until("start from zero overrides rewind") { reopened.phase == .playing && reopened.item(id)?.position == 0 }
        UPnP.refuseSeek = false
        MediaTools.failSlice = false
        reopened.seek(32)
        try await until("establish a new bookmark") { reopened.item(id)?.position == 32 }
        reopened.stopPlayback()
        await reopened.commandTail?.value
        reopened.playOriginal(id)
        try await until("original playback uses the persisted five-second rewind") {
            reopened.phase == .playing && UPnP.actual.position == 27 && reopened.item(id)?.position == 27
        }
        reopened.seek(3)
        try await until("bookmark near the beginning") { reopened.item(id)?.position == 3 }
        UPnP.actual.state = "STOPPED"
        reopened.play(id)
        try await until("remote stop followed by resume clamps a short bookmark to zero") {
            UPnP.actual.state == "PLAYING" && UPnP.actual.position == 0 && reopened.item(id)?.position == 0
        }
        print("PASS rewind on explicit resume, delayed TV and decoder retry, exact live controls and reconnect, durable failed bookmarks and restart at zero")
    }

    static func checkIndividualBookmarks(in root: URL) async throws {
        let database = root.appendingPathComponent("individual-bookmarks.json")
        let store = PlayerStore(libraryURL: database)
        defer { store.shutdown() }
        let movie = root.appendingPathComponent("Bookmark movie.mp4")
        let other = root.appendingPathComponent("Bookmark other movie.mp4")
        let episode = root.appendingPathComponent("Bookmark episode.mkv")
        MediaTools.audioByFilename[episode.lastPathComponent] = [
            MediaTrack(index: 1, language: "rus", title: "LostFilm", codec: "dts", isDefault: true),
            MediaTrack(index: 2, language: "eng", title: "Commentary", codec: "ac3")
        ]
        defer { MediaTools.audioByFilename[episode.lastPathComponent] = nil }
        for file in [movie, other, episode] { try Data([1]).write(to: file) }
        store.add([movie, other])
        try await until("both movies imported") { store.items.count == 2 }
        let movieID = store.items.first { $0.url == movie }!.id
        let otherID = store.items.first { $0.url == other }!.id
        let folder = store.createFolder(named: "Bookmark series")!
        store.add([episode])
        try await until("episode imported in its own folder") { store.items.count == 1 }
        let episodeID = store.items[0].id
        let idle = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        UPnP.actual = idle
        store.selectDevice(UPnP.receiver)
        store.play(movieID)
        try await until("movie starts") { store.phase == .playing && store.currentID == movieID }
        UPnP.actual.position = 40
        try await until("movie progress confirmed") { store.item(movieID)?.position == 40 }
        UPnP.actual.position = 43
        store.stopPlayback()
        await store.commandTail?.value
        store.play(otherID)
        try await until("second movie starts") { store.phase == .playing && store.currentID == otherID }
        UPnP.actual.position = 21
        // Some televisions report the previous TrackURI on their first status response after Play.
        UPnP.firstReportAfterNextPlay = UPnP.actual
        store.play(episodeID)
        try await until("switch directly to series with converted DTS despite a delayed previous URI") {
            store.phase == .playing && store.currentID == episodeID && UPnP.actual.uri == store.hosted?.url
        }
        UPnP.actual.position = 34
        try await until("the new series owns the confirmed bookmark after the switch") {
            store.resumeItem(in: folder)?.id == episodeID && store.item(episodeID)?.position == 34
        }
        try expect(MediaTools.lastConvertedAudioIndex == 1 && store.item(otherID)?.position == 21,
                   "switch prepares the requested soundtrack and preserves the previous movie's clock")
        // A remote seek followed by Stop can precede the first periodic position sample.
        UPnP.actual.position = 37
        store.stopPlayback()
        await store.commandTail?.value
        store.selectFolder(nil)
        store.selection = movieID
        store.shutdown()

        let reopened = PlayerStore(libraryURL: database)
        defer { reopened.shutdown() }
        try expect(reopened.item(movieID)?.position == 43 && reopened.item(otherID)?.position == 21 &&
                   reopened.item(episodeID)?.position == 37, "each file keeps its last TV time across restart")
        try expect(reopened.selection == movieID && reopened.resumeItem(in: nil)?.id == otherID &&
                   reopened.resumeItem(in: folder)?.id == episodeID, "opening a card preserves both folder reminders")
        reopened.selectDevice(UPnP.receiver)
        reopened.resumePlayback(in: nil)
        try await until("folder reminder starts the other movie at its time") {
            reopened.phase == .playing && reopened.currentID == otherID && UPnP.actual.position == 21
        }
        UPnP.firstReportAfterNextPlay = UPnP.actual
        reopened.resumePlayback(in: folder)
        try await until("switch folders through a resume reminder after a delayed previous URI") {
            reopened.phase == .playing && reopened.currentID == episodeID && UPnP.actual.position == 37
        }
        try expect(reopened.resumeItem(in: nil)?.position == 21 && reopened.resumeItem(in: folder)?.position == 37,
                   "a previous URI cannot replace either folder bookmark")
        let foreign = URL(string: "http://localhost/another-show")!
        let switchStart = UPnP.commands.count
        UPnP.firstReportAfterNextPlay = RendererStatus(state: "PLAYING", position: 14, duration: 90, uri: foreign)
        reopened.resumePlayback(in: nil)
        try await until("a genuinely different URI during the switch releases the TV") {
            reopened.phase == .awaitingDevice && reopened.hosted == nil
        }
        try expect(Array(UPnP.commands.dropFirst(switchStart)) == ["stop", "load Bookmark other movie", "play"] &&
                   reopened.item(otherID)?.position == 21 && reopened.item(episodeID)?.position == 37,
                   "a foreign URI receives no seek, second stop or replay")
        UPnP.actual = RendererStatus(state: "PLAYING", position: 14, duration: 90, uri: foreign)
        let before = UPnP.commands
        reopened.playFromBeginning(movieID)
        try await until("start over requires takeover") { reopened.requiresTakeover }
        reopened.confirmTakeover(false)
        try expect(UPnP.commands == before && reopened.item(movieID)?.position == 43 &&
                   reopened.resumeItem(in: nil)?.id == otherID, "declining restart preserves the movie, folder and TV")
        UPnP.actual = idle
        reopened.play(movieID)
        try await until("movie card resumes its own time") {
            reopened.phase == .playing && reopened.currentID == movieID && UPnP.actual.position == 43
        }
        UPnP.rejectLoads = 1
        UPnP.failNextDecoder = true
        reopened.playFromBeginning(movieID)
        try await until("TV reports failed start over") { reopened.phase == .failed }
        try expect(reopened.item(movieID)?.position == 43 && reopened.resumeItem(in: nil)?.position == 43,
                   "a decoder failure after Load retains the previous bookmark")
        UPnP.failNextDecoder = true
        let restartCommands = UPnP.commands.count
        reopened.playFromBeginning(movieID)
        try await until("restart current movie from its card") {
            reopened.phase == .playing && UPnP.actual.position == 0 && reopened.item(movieID)?.position == 0
        }
        try expect(UPnP.commands.dropFirst(restartCommands).filter { $0.hasPrefix("load ") }.count == 2,
                   "starting over retains its zero target through a decoder fallback")
        reopened.stopPlayback()
        await reopened.commandTail?.value
        reopened.shutdown()
        let verified = PlayerStore(libraryURL: database)
        defer { verified.shutdown() }
        try expect(verified.item(movieID)?.position == 0 && verified.item(otherID)?.position == 21 &&
                   verified.resumeItem(in: folder)?.position == 37, "only the restarted movie's saved time changes")
        print("PASS independent per-file bookmarks, direct switch, folder and card resume, declined restart and confirmed start over")
    }
}
