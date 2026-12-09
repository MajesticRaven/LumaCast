import Foundation

extension SessionChecks {
    static func checkTransientRendererErrors(in root: URL) async throws {
        let store = PlayerStore(libraryURL: root.appendingPathComponent("transient-renderer-error.json"))
        defer { store.shutdown() }
        let movie = root.appendingPathComponent("renderer-error-at-credits.avi")
        try Data([1]).write(to: movie)
        store.add([movie])
        try await until("import renderer error fixture") { store.selection != nil }
        guard let id = store.selection else { throw CheckError.failure("missing renderer error fixture") }
        store.device = UPnP.receiver
        store.preferences.nextEpisode = .stop
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        store.play(id)
        try await until("start renderer error fixture") { store.phase == .playing }
        guard let film = store.hosted else { throw CheckError.failure("missing renderer error film") }
        let length = 6_355.2
        film.source.duration = length
        UPnP.actual.duration = length
        UPnP.actual.position = 6_325
        try await until("confirm the bookmark at 1:45:25") { store.confirmedPosition == 6_325 }
        let commands = UPnP.commands

        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil, playbackError: true)
        try await Task.sleep(for: .milliseconds(1300))
        try expect(store.hosted === film && film.server.publishedURL == film.url && store.phase != .failed
                   && store.item(id)?.position == 6_325, "a transient error must leave the existing stream and bookmark intact")

        UPnP.actual = RendererStatus(state: "PLAYING", position: 6_326, duration: length, uri: film.url, playbackError: true)
        for time in 6_327...6_333 {
            try await Task.sleep(for: .seconds(1))
            UPnP.actual.position = Double(time)
        }
        try await until("accept a playhead still advancing despite the error flag") { store.confirmedPosition == 6_333 }
        try expect(store.hosted === film && film.server.publishedURL == film.url && UPnP.commands == commands
                   && store.item(id)?.watched == false, "playing through a sticky error must not reload the same episode or complete it early")

        UPnP.actual.playbackError = false
        UPnP.actual.position = 6_353
        try await until("confirm a real final position") { store.confirmedPosition == 6_353 }
        UPnP.actual = RendererStatus(state: "STOPPED", position: 6_355, duration: length, uri: film.url, playbackError: true)
        try await until("finish at the explicit end of the same stream") { store.phase == .ended }
        try expect(store.item(id)?.watched == true && UPnP.commands == commands,
                   "the receiver's explicit EOF can finish an episode even when the stale flag remains")
        print("PASS transient and sticky TV errors keep the video playing and still recognize a confirmed EOF")
    }

    static func checkRemoteRewindConfirmation(in root: URL) async throws {
        let store = PlayerStore(libraryURL: root.appendingPathComponent("remote-rewind.json"))
        defer { store.shutdown() }
        let movie = root.appendingPathComponent("remote-rewind.avi")
        try Data([1]).write(to: movie)
        store.add([movie])
        try await until("import remote rewind fixture") { store.selection != nil }
        guard let id = store.selection else { throw CheckError.failure("missing remote rewind fixture") }
        store.device = UPnP.receiver
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        store.play(id)
        try await until("start remote rewind fixture") { store.phase == .playing }
        guard let film = store.hosted else { throw CheckError.failure("missing remote rewind film") }
        film.source.duration = 6_161
        UPnP.actual.duration = 6_161
        UPnP.actual.position = 4_800
        store.recordReceiverClock(UPnP.actual, for: film)
        try expect(store.item(id)?.position == 4_800, "establish the saved position at 1:20:00")

        var earlyReport = UPnP.actual
        earlyReport.position = 1_200
        store.recordReceiverClock(earlyReport, for: film)
        store.persist()
        try expect(store.confirmedPosition == 4_800 && store.item(id)?.position == 4_800 && store.positionBeforeRemoteRewind == nil
                   && store.displayPosition(at: Date()).rounded(.down) >= 4_800,
                   "a lone reading of 20:00 cannot roll back the visible or saved position")
        try await until("next valid sample clears the suspected rewind") { !film.awaitingRewindConfirmation }
        try expect(store.item(id)?.position == 4_800, "the temporary clock rollback did not change the bookmark")

        UPnP.actual.position = 1_200
        try await until("stable remote rewind takes effect") { store.confirmedPosition == 1_200 }
        try expect(store.item(id)?.position == 1_200 && store.positionBeforeRemoteRewind == 4_800,
                   "accept a confirmed remote rewind and retain the previous position")
        store.returnToPositionBeforeRemoteRewind()
        try await until("return to the position before remote rewind") {
            store.confirmedPosition == 4_800 && store.positionBeforeRemoteRewind == nil
        }
        store.seek(60)
        try await until("an explicit app seek commits normally") { store.confirmedPosition == 60 }

        UPnP.actual.position = 4_800
        try await until("restore the late position") { store.confirmedPosition == 4_800 }
        UPnP.actual.position = 1_200
        store.stopPlayback()
        await store.commandTail?.value
        try expect(store.item(id)?.position == 4_800, "Stop cannot persist a lone large rewind reading")
        print("PASS remote rewind confirmation prevents a transient one-hour rollback and preserves intentional seeks")
    }

    static func checkShortRewind(in root: URL) async throws {
        let store = PlayerStore(libraryURL: root.appendingPathComponent("short-rewind.json"))
        defer { store.shutdown(); UPnP.refuseSeek = false }
        let movie = root.appendingPathComponent("short-rewind.avi")
        try Data([1]).write(to: movie)
        store.add([movie])
        try await until("import short rewind fixture") { store.selection != nil }
        guard let id = store.selection else { throw CheckError.failure("missing short rewind fixture") }
        store.device = UPnP.receiver
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        store.play(id)
        try await until("start short rewind fixture") { store.phase == .playing }
        guard let film = store.hosted else { throw CheckError.failure("missing short rewind film") }
        store.duration = 6_161
        film.source.duration = store.duration
        UPnP.actual.duration = store.duration
        UPnP.actual.position = 5_394
        store.recordReceiverClock(UPnP.actual, for: film)
        UPnP.actual.position = 5_400
        store.rewindTenSeconds()
        await store.commandTail?.value
        try expect(store.item(id)?.position == 5_390 && store.hosted === film && store.phase == .playing,
                   "rewind from the TV's current 1:30:00 to 1:29:50, even if the last poll was earlier")

        UPnP.actual.position = 5_400
        UPnP.actual.state = "PAUSED_PLAYBACK"
        UPnP.refuseSeek = true
        store.rewindTenSeconds()
        await store.commandTail?.value
        try expect(store.item(id)?.position == 5_390 && store.hosted?.offset == 5_390 && store.phase == .paused,
                   "with native seek refused, start the server seek near the same absolute position and keep pause")
        print("PASS ten-second rewind after one hour, live clock, and paused server fallback")
    }

    static func checkReceiverClockAndRemoteSeek(in root: URL) async throws {
        try await checkActivePreparedReplay(in: root)
        let store = PlayerStore(libraryURL: root.appendingPathComponent("receiver-boundaries.json"))
        defer {
            store.shutdown()
            UPnP.refuseSeek = false
            MediaTools.delaySlice = false
        }
        let urls = ["Boundary 1.mp4", "Boundary 2.mp4"].map { root.appendingPathComponent($0) }
        for url in urls { try Data([1]).write(to: url) }
        store.add(urls)
        try await until("two boundary fixtures") { store.items.count == 2 }
        let id = store.items[0].id
        store.device = UPnP.receiver
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: nil, uri: nil)
        store.play(id)
        try await until("fixture begins") { store.currentID == id && store.phase == .playing }
        store.seek(18)
        try await until("accepted bookmark") { store.confirmedPosition == 18 }
        let commands = UPnP.commands
        UPnP.actual.state = "STOPPED"
        UPnP.actual.position = 86_400
        try await until("invalid clock stops without EOF", seconds: 5) { store.phase == .paused }
        try expect(store.item(id)?.position == 18 && store.item(id)?.watched == false && UPnP.commands == commands,
                   "an invalid terminal clock cannot complete the film or start its neighbour")

        UPnP.actual.state = "PAUSED_PLAYBACK"
        UPnP.actual.position = 18
        UPnP.refuseSeek = true
        MediaTools.delaySlice = true
        store.seek(42)
        try await until("server seek is preparing") { store.canCancelPreparation }
        UPnP.actual.state = "PLAYING"
        MediaTools.delaySlice = false
        try await until("seek completes at requested position") { store.hosted?.offset == 42 && store.phase != .preparing }
        try expect(store.phase == .playing && UPnP.actual.state == "PLAYING", "remote Play during a paused seek survives reloading the new window")

        try await checkAdaptivePolling(store)
        // Reproduce a container of unknown duration with only a final track duration on the TV.
        store.preferences.nextEpisode = .stop
        let film = store.hosted!
        store.duration = 0
        film.source.duration = 0
        UPnP.actual.state = "STOPPED"
        UPnP.actual.position = 27
        UPnP.actual.duration = 27
        store.startPolling(film, ticket: store.generation)
        try await until("use final receiver duration to recognize EOF") { store.phase == .ended }
        try expect(store.duration == 69 && store.item(id)?.watched == true,
                   "final duration is converted from the seek window to the full timeline")
        print("PASS out-of-range receiver clocks, remote Play during window preparation and duration first reported at EOF")
    }

    static func checkActivePreparedReplay(in root: URL) async throws {
        let store = PlayerStore(libraryURL: root.appendingPathComponent("active-replay.json"))
        let previousDirectory = MediaTools.temporaryCopiesIn
        let previousSeek = UPnP.refuseSeek
        MediaTools.temporaryCopiesIn = root
        defer {
            store.shutdown()
            MediaTools.temporaryCopiesIn = previousDirectory
            UPnP.refuseSeek = previousSeek
            MediaTools.delaySubtitlePreparation = false
        }
        let input = root.appendingPathComponent("active-replay.avi")
        let srt = root.appendingPathComponent("active-replay.srt")
        try Data([1]).write(to: input)
        try Data([1]).write(to: srt)
        store.add([input])
        try await until("import active replay fixture") { store.selection != nil }
        guard let id = store.selection else { throw CheckError.failure("missing active episode") }
        store.setSubtitlesEnabled(true, for: id)
        store.setExternalSubtitle(srt, for: id)
        try await until("select active subtitles") { store.item(id)?.externalSubtitle?.url == srt }
        store.device = UPnP.receiver
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: nil, uri: nil)
        store.playRemuxed(id)
        try await until("prepared full episode") { store.phase == .playing }
        guard let full = store.hosted?.source.media.url, full != input else { throw CheckError.failure("expected prepared episode") }
        let count = MediaTools.subtitleRequests.count
        UPnP.refuseSeek = true
        store.seek(30)
        try await until("playing a server seek window") { store.hosted?.offset == 30 && store.phase == .playing }
        UPnP.refuseSeek = false
        store.playFromBeginning(id)
        await store.commandTail?.value
        try await until("restart full episode from seek window") { store.phase == .playing && store.position == 0 }
        try expect(store.hosted?.source.media.url == full && store.hosted?.offset == 0 &&
                   MediaTools.subtitleRequests.count == count, "reuse full prepared bytes after a server seek")
        store.playRemuxed(id)
        await store.commandTail?.value
        try expect(store.hosted?.source.media.url == full && MediaTools.subtitleRequests.count == count,
                   "repeating the same format does not rewrite the active episode")
        for file in [full, input, srt] {
            try Data([3, 4, 5, 6]).write(to: file)
            let prior = store.hosted?.source.media.url
            store.playFromBeginning(id)
            await store.commandTail?.value
            try await until("reload modified input, output or subtitle") { store.phase == .playing }
            try expect(store.hosted?.source.media.url != prior, "reject obsolete active copy after editing " + file.lastPathComponent)
        }
        for losesNetwork in [false, true] {
            guard let film = store.hosted else { throw CheckError.failure("missing stream before interruption") }
            UPnP.actual.position = 17
            try await until("TV confirms the interrupted episode") { film.playbackConfirmed && store.confirmedPosition == 17 }
            let count = MediaTools.subtitleRequests.count
            let commands = UPnP.commands
            if losesNetwork {
                store.waitForDevice("Test receiver unavailable")
                store.device = UPnP.receiver
            } else {
                UPnP.actual.uri = URL(string: "http://127.0.0.1/other-player")
                try await until("release foreign session") { store.hosted == nil }
                store.play(id)
                try await until("ask before replacing foreign playback") { store.requiresTakeover }
                store.confirmTakeover(false)
            }
            try expect(film.server.publishedURL == nil && UPnP.commands == commands, "revoke our URL without changing the receiver")
            UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: nil, uri: nil)
            store.play(id)
            try await until("resume episode after interruption") { store.phase == .playing && store.position == 17 }
            try expect(store.hosted?.source.media.url == film.source.media.url && store.hosted?.url != film.url &&
                       MediaTools.subtitleRequests.count == count, "reconnect to a new URL without repeating preparation")
        }
        let other = root.appendingPathComponent("switch-pending.avi")
        try Data([0]).write(to: other)
        store.add([other])
        try await until("import other series") { store.items.contains { $0.url == other } }
        guard let otherID = store.items.first(where: { $0.url == other })?.id else { throw CheckError.failure("missing second series") }
        MediaTools.delaySubtitlePreparation = true
        for receiverState in ["PLAYING", "PAUSED_PLAYBACK"] {
            let previous = store.hosted
            let before = UPnP.commands.count
            let preparations = MediaTools.subtitleRequests.count
            store.playRemuxed(otherID)
            try await until("second series is preparing") { store.canCancelPreparation && MediaTools.subtitleRequests.count > preparations }
            UPnP.actual.state = receiverState
            UPnP.actual.position = 23
            store.play(id)
            try await until("continue first series") { store.phase == .playing && store.confirmedPosition == 23 }
            try expect(store.hosted === previous && UPnP.commands.dropFirst(before) == (receiverState == "PLAYING" ? [] : ["play"]) &&
                       MediaTools.subtitleRequests.count == preparations + 1, "return during preparation keeps the first URI and remote clock")
        }
        print("PASS reuse current full film, interrupted playback and return during preparation; validate source, output and subtitles")
    }

    private static func checkAdaptivePolling(_ store: PlayerStore) async throws {
        guard let film = store.hosted, film.offset > 0 else { throw CheckError.failure("expected a seek window") }
        // Use the actual poller with a whole-second receiver clock.
        let start = ProcessInfo.processInfo.systemUptime
        try await until("stable advancing clock reduces receiver polls", seconds: 10) {
            UPnP.actual.position = 4 + floor(ProcessInfo.processInfo.systemUptime - start)
            return store.positionSampleInterval == 3 && store.positionSampleTime != nil
        }
        let confirmed = store.confirmedPosition
        let sample = store.positionSampleTime!
        try expect(store.displayPosition(at: sample.addingTimeInterval(2)) == confirmed + 2 &&
                   store.displayPosition(at: sample.addingTimeInterval(15)) == confirmed + 3 &&
                   store.item(film.id)?.position == confirmed,
                   "the visible clock covers the poll interval and the bookmark uses only confirmed receiver time")
        UPnP.actual.position = 1
        try await until("remote rewind restores rapid polling") {
            store.confirmedPosition == film.offset + 1 && store.positionSampleInterval == 1
        }
        try await until("stationary receiver freezes its visible clock") {
            store.positionSampleTime == nil && store.displayPosition(at: Date()) == store.confirmedPosition
        }
        // A remuxed window's clock is relative. Stay responsive for the last
        // seconds of the original film, even after multiple normal samples.
        for secondsLeft in (1...5).reversed() {
            let target = film.source.duration - Double(secondsLeft)
            UPnP.actual.position = target - film.offset
            try await until("sample near the absolute end") { store.confirmedPosition == target }
            try expect(store.positionSampleInterval == 1, "poll every second near EOF")
        }
        print("PASS adaptive receiver polls, smooth bounded display, remote rewind, stalled clock and fast checks near the end of a seek window")
    }

    static func checkEmbeddedSubtitleLanguage(in root: URL) async throws {
        let store = PlayerStore(libraryURL: root.appendingPathComponent("subtitle-language.json"))
        let movie = root.appendingPathComponent("captioned.mkv")
        let srt = root.appendingPathComponent("additional.srt")
        try Data([0]).write(to: movie)
        try Data([0]).write(to: srt)
        MediaTools.subtitleTracksByFile[movie.lastPathComponent] = [
            MediaTrack(index: 4, language: "rus", title: "Russian", codec: "subrip"),
            MediaTrack(index: 7, language: "ukr", title: "Ukrainian", codec: "subrip")
        ]
        defer {
            store.shutdown()
            MediaTools.subtitleTracksByFile[movie.lastPathComponent] = nil
            MediaTools.delaySubtitlePreparation = false
            MediaTools.temporaryCopiesIn = nil
            UPnP.refuseSeek = false
        }
        store.add([movie])
        try await until("subtitle languages probed") { store.selectedItem?.info?.subtitleTracks.count == 2 }
        guard let id = store.selection else { throw CheckError.failure("missing captioned movie") }
        store.setExternalSubtitle(srt, for: id)
        try await until("external SRT attached") { store.item(id)?.externalSubtitle?.url == srt }
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        store.selectDevice(UPnP.receiver)
        store.playOriginal(id)
        try await until("original started with subtitles off") { store.phase == .playing }
        let before = UPnP.commands
        let preparations = MediaTools.subtitleRequests.count
        store.selectSubtitleTrack(4, for: id)
        try expect(store.item(id)?.subtitleIndex == 4 && store.item(id)?.subtitlesEnabled == false &&
                   store.phase == .playing && UPnP.commands == before && MediaTools.subtitleRequests.count == preparations,
                   "preselection while off does not reload the film")
        UPnP.actual.position = 26
        store.setSubtitlesEnabled(true, for: id)
        try await until("chosen Russian track in original mode") {
            store.phase == .playing && store.hosted?.prepared.mediaInfo.subtitleTracks.map(\.index) == [4]
        }
        try expect(UPnP.actual.position == 26 && MediaTools.subtitleRequests.last?.external == nil,
                   "position retained, unused SRT excluded")
        store.togglePause()
        try await until("pause before switching language") { store.phase == .paused }
        store.selectSubtitleTrack(7, for: id)
        try await until("Ukrainian only, still paused") {
            store.phase == .paused && UPnP.actual.state == "PAUSED_PLAYBACK" && store.hosted?.prepared.mediaInfo.subtitleTracks.map(\.index) == [7]
        }
        try expect(store.position == 26, "switching languages preserves paused time")
        let pausedURI = UPnP.actual.uri
        MediaTools.delaySubtitlePreparation = true
        store.selectSubtitleTrack(4, for: id)
        try await until("language change cancellable") { store.canCancelPreparation }
        store.cancelPreparation()
        MediaTools.delaySubtitlePreparation = false
        try expect(store.phase == .paused && store.item(id)?.subtitleIndex == 7 && UPnP.actual.uri == pausedURI,
                   "cancel restores the language of the live stream")
        UPnP.refuseSeek = true
        store.seek(44)
        try await until("server seek with selected language") { store.phase == .paused && store.hosted?.offset == 44 }
        try expect(store.hosted?.prepared.mediaInfo.subtitleTracks.map(\.index) == [7], "seek window retains just Ukrainian")
        UPnP.refuseSeek = false
        UPnP.actual.state = "STOPPED"
        store.setExternalSubtitle(srt, for: id)
        try await until("reselecting the attached SRT supersedes the embedded choice after remote Stop") {
            store.item(id)?.subtitleIndex == nil && store.phase == .paused
        }
        store.play(id)
        try await until("explicit resume uses external SRT after original session") {
            store.phase == .playing && store.hosted?.source.subtitles.externalURL == srt && UPnP.actual.position == 44
        }
        try expect(MediaTools.subtitleRequests.last?.index == nil && MediaTools.subtitleRequests.last?.external == srt &&
                   store.item(id)?.externalSubtitle?.url == srt, "external selection restored without dropping the attachment")
        MediaTools.temporaryCopiesIn = root
        store.selectSubtitleTrack(4, for: id)
        try await until("prepared Russian copy") { store.phase == .playing && store.hosted?.source.subtitles.index == 4 }
        let russianCopy = store.hosted?.prepared.url
        store.stopPlayback()
        await store.commandTail?.value
        store.selectSubtitleTrack(7, for: id)
        store.play(id)
        try await until("Play with Ukrainian after explicit Stop") { store.phase == .playing }
        try expect(store.hosted?.source.subtitles.index == 7 && store.hosted?.prepared.url != russianCopy,
                   "a recently prepared copy in the wrong language is never reused")
        print("PASS preselect, apply and cancel embedded languages on the TV, seek, paused clock, SRT after Stop and language-specific cache")
    }

    static func checkEarlySeekRemoteStopAndOfflineEOF(in root: URL) async throws {
        let database = root.appendingPathComponent("early-seek-stop-and-eof.json")
        let store = PlayerStore(libraryURL: database)
        MediaTools.sourceHasSubtitles = true
        defer {
            store.shutdown()
            MediaTools.sourceHasSubtitles = false
            MediaTools.delaySubtitlePreparation = false
            UPnP.refuseSeek = false
            UPnP.online = true
            FileServer.reachable = true
            FileServer.statusAfterPublication = nil
        }
        let folder = store.createFolder(named: "Playback history")!
        store.add(["S1E1.mp4", "S1E2.mp4", "S1E10.mp4"].map { root.appendingPathComponent("films/" + $0) })
        try await until("three episodes for early seek") { store.items.count == 3 }
        let ids = store.items.map(\.id)
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        store.selectDevice(UPnP.receiver)
        store.play(ids[0])
        try await until("first starts") { store.phase == .playing }
        UPnP.actual.position = 12
        try await until("first bookmark recorded") { store.resumeItem(in: folder)?.position == 12 }
        store.play(ids[1])
        try await until("second starts") { store.phase == .playing && store.currentID == ids[1] }
        try expect(store.hosted?.playbackConfirmed == false, "second has not yet produced an advancing clock")
        UPnP.refuseSeek = true
        store.seek(60)
        try await until("server seek becomes the folder's bookmark") {
            store.phase == .playing && store.hosted?.offset == 60 && store.resumeItem(in: folder)?.id == ids[1]
        }
        UPnP.actual.position = 13
        try await until("absolute time in window recorded") { store.resumeItem(in: folder)?.position == 73 }
        store.shutdown()
        UPnP.refuseSeek = false

        let reopened = PlayerStore(libraryURL: database)
        defer { reopened.shutdown() }
        try expect(reopened.resumeItem(in: folder)?.id == ids[1] && reopened.resumeItem(in: folder)?.position == 73,
                   "reopen returns to the second episode and its absolute time")
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        reopened.selectDevice(UPnP.receiver)
        reopened.resumePlayback(in: folder)
        try await until("stored bookmark restored") { reopened.phase == .playing && UPnP.actual.position == 73 }
        UPnP.actual.state = "STOPPED"
        try await until("retained URI stopped by remote", seconds: 7) { reopened.phase == .paused }
        let commands = UPnP.commands
        let preparations = MediaTools.subtitleRequests.count
        reopened.setSubtitlesEnabled(true, for: ids[1])
        await reopened.commandTail?.value
        try expect(UPnP.commands == commands && MediaTools.subtitleRequests.count == preparations &&
                   reopened.hosted?.source.subtitlesEnabled == false, "changing stopped subtitles defers work until Play")
        reopened.togglePause()
        try await until("explicit Resume plays with new subtitles") {
            reopened.phase == .playing && reopened.hosted?.source.subtitlesEnabled == true && UPnP.actual.position == 73
        }
        try expect(UPnP.commands.dropFirst(commands.count) == ["load S1E2", "play", "seek"],
                   "one explicit resume loads the changed program and restores the clock")

        MediaTools.delaySubtitlePreparation = true
        let activeCommands = UPnP.commands
        reopened.setSubtitlesEnabled(false, for: ids[1])
        try await until("active change waiting for preparation") { reopened.canCancelPreparation }
        UPnP.actual.state = "STOPPED"
        MediaTools.delaySubtitlePreparation = false
        await reopened.commandTail?.value
        try expect(UPnP.commands == activeCommands && reopened.phase == .paused, "a new physical Stop during preparation wins")
        reopened.resumePlayback(in: folder)
        try await until("folder resume uses pending change after physical stop") {
            reopened.phase == .playing && reopened.hosted?.source.subtitlesEnabled == false
        }
        reopened.preferences.nextEpisode = .stop
        UPnP.actual.position = 95
        try await until("near end before disconnect") { reopened.resumeItem(in: folder)?.position == 95 }
        UPnP.online = false
        try await until("lost route before EOF", seconds: 7) { reopened.phase == .reconnecting }
        UPnP.actual.state = "STOPPED"
        UPnP.actual.position = 100
        FileServer.reachable = false
        let beforeEOF = UPnP.commands
        UPnP.online = true
        try await until("recover buffered EOF") { reopened.phase == .ended }
        try expect(UPnP.commands == beforeEOF && reopened.item(ids[1])?.watched == true &&
                   reopened.resumeItem(in: folder)?.id == ids[2], "finish the episode without replaying its tail")
        reopened.preferences.nextEpisode = .immediately
        reopened.play(ids[0])
        try await until("start first episode again") { reopened.phase == .playing && reopened.currentID == ids[0] }
        guard let previous = reopened.hosted else { throw CheckError.failure("missing active film before rebind") }
        let beforeRebind = UPnP.commands.count
        FileServer.reachable = false
        FileServer.statusAfterPublication = RendererStatus(state: "STOPPED", position: 100, duration: 100, uri: previous.url)
        reopened.startRecovery(previous, ticket: reopened.invalidate())
        try await until("EOF during rebind autoplays next unwatched episode") {
            reopened.phase == .playing && reopened.currentID == ids[2]
        }
        try expect(reopened.item(ids[0])?.watched == true &&
                   UPnP.commands.dropFirst(beforeRebind) == ["load S1E10", "play"],
                   "the final route check never reloads the old film before autoplay")
        print("PASS early seek bookmark across relaunch, explicit resume after stopped track changes, remote stop during preparation and offline EOF")
    }

    static func checkWatchedAfterReopen(in root: URL) async throws {
        let directory = root.appendingPathComponent("watched-on-disk")
        let database = root.appendingPathComponent("watched-history.json")
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        for number in 1...4 { try Data([0]).write(to: directory.appendingPathComponent("Episode-\(number).mp4")) }
        let store = PlayerStore(libraryURL: database)
        defer { store.shutdown() }
        guard let folder = store.linkFolder(at: directory) else { throw CheckError.failure("link watched series") }
        try await until("first linked scan") { store.items.count == 4 }
        let ids = store.items.map(\.id)
        let previousDuration = MediaTools.probeDuration
        defer { MediaTools.probeDuration = previousDuration }
        MediaTools.probeDuration = 100.75
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        store.preferences.nextEpisode = .stop
        store.selectDevice(UPnP.receiver)
        store.play(ids[0])
        try await until("first episode reaches receiver") { store.phase == .playing }
        UPnP.actual.position = 41
        try await until("first episode confirmed") { store.resumeItem(in: folder)?.position == 41 }
        let commands = UPnP.commands
        let initialDisplay = store.queueDisplayRevision
        UPnP.actual.state = "STOPPED"
        UPnP.actual.position = 100
        UPnP.actual.duration = 100.75
        try await until("whole-second final clock marks the episode") { store.phase == .ended }
        try expect(store.item(ids[0])?.watched == true && store.item(ids[0])?.position == 0 &&
                   store.queueDisplayRevision > initialDisplay && store.displayedPlaybackID == nil &&
                   store.resumeItem(in: folder)?.id == ids[1] && UPnP.commands == commands,
                   "EOF refreshes the displayed row and next reminder without autoplay")

        let revision = store.libraryRevision
        let beforeManual = store.queueDisplayRevision
        store.setWatched(true, for: ids[2])
        try expect(store.libraryRevision != revision && store.queueDisplayRevision > beforeManual,
                   "a manual mark immediately queues a durable snapshot and refreshes the row")
        store.setWatched(true, for: ids[3])
        store.setWatched(false, for: ids[3])
        store.shutdown()

        let reopened = PlayerStore(libraryURL: database)
        defer { reopened.shutdown() }
        try expect(reopened.selectedFolderID == folder && reopened.items.map(\.watched) == [true, false, true, false] &&
                   reopened.resumeItem(in: folder)?.id == ids[1] && reopened.preferences.nextEpisode == .stop && reopened.displayedPlaybackID == nil,
                   "automatic, manual and cleared marks are present at launch before scanning")
        try Data([0]).write(to: directory.appendingPathComponent("Episode-5.mp4"))
        try await until("rescan preserves watched history") { reopened.items.count == 5 }
        try expect(reopened.items.map(\.watched) == [true, false, true, false, false], "new files are unwatched and old marks survive scanning")
        reopened.setWatched(false, for: ids[0])
        reopened.setWatched(true, for: ids[1])
        reopened.shutdown()
        let again = PlayerStore(libraryURL: database)
        defer { again.shutdown() }
        try expect(again.items.map(\.watched) == [false, true, true, false, false] &&
                   again.resumeItem(in: folder)?.id == ids[3], "clearing a former automatic mark and marking a second episode survive immediate quit")
        print("PASS natural EOF without autoplay, manual watched and unwatched flags, immediate quit, two reopens and a linked-folder rescan")
    }

    static func checkRemoteResumeAndCompletion(in root: URL) async throws {
        try await checkResumeWithNewAudio(in: root)
        let store = PlayerStore(libraryURL: root.appendingPathComponent("transition.json"))
        defer {
            store.shutdown()
            MediaTools.delaySubtitlePreparation = false
            MediaTools.failSlice = false
            UPnP.refuseSeek = false
        }
        let a = store.createFolder(named: "Remote playback")!
        store.add(["S1E1.mp4", "S1E2.mp4"].map { root.appendingPathComponent("films").appendingPathComponent($0) })
        try await until("import remote episodes") { store.items.count == 2 }
        let first = store.items[0].id, next = store.items[1].id
        _ = store.createFolder(named: "Second series")
        store.add([root.appendingPathComponent("films/S1E10.mp4")])
        try await until("import second series") { store.items.count == 1 }
        let other = store.items[0].id
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        store.selectDevice(UPnP.receiver)
        store.play(first)
        try await until("begin remote control playback") { store.phase == .playing }
        UPnP.actual.position = 40
        try await until("save the initial bookmark") { store.resumeItem(in: a)?.position == 40 }
        UPnP.actual.state = "STOPPED"
        try await until("remote stop with retained URI", seconds: 7) { store.phase == .paused }
        let commands = UPnP.commands
        UPnP.actual.state = "PLAYING"
        UPnP.actual.position = 62
        try await until("remote Play restores clock observation", seconds: 8) { store.phase == .playing && store.position == 62 }
        try expect(store.message.isEmpty && UPnP.commands == commands && store.resumeItem(in: a)?.position == 62,
                   "remote Play resumes history without sending another Play or Load")

        MediaTools.delaySubtitlePreparation = true
        let preparations = MediaTools.subtitleRequests.count
        store.playRemuxed(other)
        try await until("prepare the explicitly chosen second series") { MediaTools.subtitleRequests.count > preparations }
        UPnP.actual.state = "STOPPED"
        UPnP.actual.position = 100
        try await until("commit EOF before the receiver drops the old URI") { store.item(first)?.watched == true }
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        MediaTools.delaySubtitlePreparation = false
        try await until("switch after the previous receiver reported EOF") { store.phase == .playing && store.currentID == other }
        try expect(store.item(first)?.watched == true && store.item(first)?.position == 0 && store.resumeItem(in: a)?.id == next,
                   "commit the finished episode and next reminder in the previous series")
        let switched = UPnP.commands.dropFirst(commands.count).filter { $0.hasPrefix("load ") }
        try expect(switched == ["load S1E10"], "do not auto-start a third episode over the requested switch")

        store.stopPlayback()
        await store.commandTail?.value
        store.selectFolder(a)
        store.selection = next
        store.item(next)?.position = 62
        UPnP.refuseSeek = true
        MediaTools.failSlice = true
        store.playOriginal(next)
        try await until("offer start from the beginning after a failed bookmark") { store.canRestartFromBeginning }
        store.restartFromBeginning()
        try await until("start original at zero") { store.phase == .playing && store.position == 0 }
        try expect(store.hosted?.source.forcedOriginal == true &&
                   store.item(next)?.position == 0,
                   "starting from zero keeps the one-time original mode")
        print("PASS remote Play after Stop, previous series EOF during preparation and restart with original playback mode")
    }

    private static func checkResumeWithNewAudio(in root: URL) async throws {
        let file = root.appendingPathComponent("Stopped audio switch.mp4")
        try Data([1]).write(to: file)
        let store = PlayerStore(libraryURL: root.appendingPathComponent("stopped-audio-switch.json"))
        MediaTools.audioByFilename[file.lastPathComponent] = [
            MediaTrack(index: 1, language: "eng", title: "English", codec: "aac"),
            MediaTrack(index: 2, language: "rus", title: "Russian", codec: "aac")
        ]
        defer {
            store.shutdown()
            MediaTools.audioByFilename[file.lastPathComponent] = nil
        }
        store.add([file])
        try await until("read audio tracks") { store.selectedItem?.info?.audioTracks.count == 2 }
        guard let id = store.selection else { throw CheckError.failure("missing stopped audio fixture") }
        store.device = UPnP.receiver
        store.preferences.resumeRewind = .fiveSeconds
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        store.selectAudio(1)
        store.play(id)
        try await until("start first language") { store.phase == .playing && store.hosted?.source.selectedAudioIndex == 1 }
        UPnP.actual.position = 42
        try await until("save the clock before remote Stop") { store.confirmedPosition == 42 }
        UPnP.actual.state = "STOPPED"
        try await until("stop with retained URI", seconds: 7) { store.phase == .paused && store.hosted != nil }
        let before = UPnP.commands.count
        store.selectAudio(2)
        await store.commandTail?.value
        try expect(UPnP.commands.count == before, "changing tracks must not start a remotely stopped renderer")
        store.togglePause()
        try await until("resume at the saved clock with the updated track") {
            store.phase == .playing && store.hosted?.source.selectedAudioIndex == 2 && store.confirmedPosition == 37
        }
        try expect(Array(UPnP.commands.dropFirst(before)) == ["load Stopped audio switch", "play", "seek"],
                   "resume after changing audio loads exactly once and applies the configured rewind")
        print("PASS explicit Resume after TV Stop applies the new audio and keeps the configured rewind")
    }
}
