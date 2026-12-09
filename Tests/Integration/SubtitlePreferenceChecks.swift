import Foundation

extension SessionChecks {
    static func checkPreferredSubtitles(in root: URL) async throws {
        let manifest = root.appendingPathComponent("preferred-subtitles.json")
        let store = PlayerStore(libraryURL: manifest)
        let movie = root.appendingPathComponent("multilingual-series.mkv")
        let srt = root.appendingPathComponent("multilingual-series.srt")
        try Data([0]).write(to: movie)
        try Data([1]).write(to: srt)
        MediaTools.subtitleTracksByFile[movie.lastPathComponent] = [
            MediaTrack(index: 2, language: "rus", title: "Forced", codec: "subrip", isDefault: true, subtitleRoles: [.forced]),
            MediaTrack(index: 4, language: "ru", title: "Full", codec: "subrip"),
            MediaTrack(index: 7, language: "ger", title: "Deutsch", codec: "subrip")
        ]
        MediaTools.temporaryCopiesIn = root
        defer {
            MediaTools.subtitleTracksByFile[movie.lastPathComponent] = nil
            MediaTools.delaySubtitlePreparation = false
            MediaTools.temporaryCopiesIn = nil
            store.shutdown()
        }
        guard let folder = store.createFolder(named: "Series with subtitles") else { throw CheckError.failure("missing series") }
        store.add([movie])
        try await until("series subtitle metadata") { store.selectedItem?.info?.subtitleTracks.count == 3 }
        guard let id = store.selection else { throw CheckError.failure("missing episode") }
        store.preferences.subtitleLanguage = "ru"
        UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
        store.selectDevice(UPnP.receiver)
        store.play(id)
        try await until("new episode starts without subtitles") { store.phase == .playing && store.hosted?.source.subtitles == .off }
        UPnP.actual.position = 30
        store.setSubtitlesEnabled(true, for: id)
        try await until("prefer full Russian over default forced") { store.phase == .playing && store.hosted?.source.subtitles == .embedded(4) }
        try expect(store.item(id)?.subtitleIndex == nil && UPnP.actual.position == 30, "inherited choice keeps the item and clock intact")
        store.togglePause()
        try await until("pause inherited captions") { store.phase == .paused }
        store.setFolderSettings(.init(subtitleLanguage: "de"), in: folder)
        try await until("folder language overrides app on a paused TV") {
            store.phase == .paused && store.hosted?.source.subtitles == .embedded(7) && UPnP.actual.state == "PAUSED_PLAYBACK"
        }
        let before = UPnP.actual.uri
        store.preferences.subtitleLanguage = "uk"
        try expect(store.phase == .paused && UPnP.actual.uri == before && store.loadingRequest == nil, "global changes skip a folder override")
        store.recentPreparation.clear()
        MediaTools.delaySubtitlePreparation = true
        store.setFolderSettings(.init(subtitleLanguage: "ru"), in: folder)
        try await until("cancel new folder language") { store.canCancelPreparation }
        store.cancelPreparation()
        MediaTools.delaySubtitlePreparation = false
        guard let film = store.hosted else { throw CheckError.failure("missing paused TV session") }
        try expect(!store.applyPendingSubtitles(to: film, playing: false, preserveLiveState: true) &&
                   film.source.subtitles == .embedded(7) && store.item(id)?.subtitleIndex == nil && UPnP.actual.position == 30,
                   "cancellation keeps inherited selection without issuing another remux or creating an explicit override")
        store.play(id)
        try await until("retry preferred Russian on explicit Play") { store.phase == .playing && store.hosted?.source.subtitles == .embedded(4) }
        store.selectSubtitleTrack(2, for: id)
        try await until("explicit forced track supersedes language") { store.phase == .playing && store.hosted?.source.subtitles == .embedded(2) }
        store.setFolderSettings(.init(), in: folder)
        try expect(store.loadingRequest == nil && store.hosted?.source.subtitles == .embedded(2), "explicit track ignores changed preference")
        store.selectSubtitleTrack(nil, for: id)
        try await until("missing Ukrainian falls back to automatic") {
            store.phase == .playing && store.hosted?.source.subtitles == .automatic && store.hosted?.prepared.mediaInfo.subtitleTracks.count == 3
        }
        store.preferences.subtitleLanguage = "ru"
        try await until("prefer Russian again") { store.phase == .playing && store.hosted?.source.subtitles == .embedded(4) }
        store.setExternalSubtitle(srt, for: id)
        try await until("attached SRT wins over inherited Russian") { store.phase == .playing && store.hosted?.source.subtitles == .external(srt) }
        store.setExternalSubtitle(nil, for: id)
        try await until("removing attachment restores inherited Russian") { store.phase == .playing && store.hosted?.source.subtitles == .embedded(4) }
        let russianCopy = store.hosted?.prepared.url
        store.stopPlayback()
        await store.commandTail?.value
        store.setFolderSettings(.init(subtitleLanguage: "de"), in: folder)
        store.play(id)
        try await until("German after explicit Stop") { store.phase == .playing && store.hosted?.source.subtitles == .embedded(7) }
        try expect(store.hosted?.prepared.url != russianCopy && store.item(id)?.subtitleIndex == nil, "replay cannot reuse a cached copy in the wrong language")
        store.shutdown()
        let reopened = PlayerStore(libraryURL: manifest)
        defer { reopened.shutdown() }
        try expect(reopened.preferences.subtitleLanguage == "ru" && reopened.folderPlaybackSettings[folder]?.subtitleLanguage == "de" &&
                   reopened.item(id)?.subtitlesEnabled == true && reopened.item(id)?.subtitleIndex == nil, "global, folder and file choices survive relaunch independently")
        print("PASS inherited subtitle languages, full and forced tracks, paused changes, cancellation, SRT, fallback, replay cache and relaunch")
        try await checkTrackChangesDuringNextEpisode(in: root)
    }

    private static func checkTrackChangesDuringNextEpisode(in root: URL) async throws {
        let store = PlayerStore(libraryURL: root.appendingPathComponent("next-episode-track-change.json"))
        let first = root.appendingPathComponent("SlowTV1.mkv")
        let second = root.appendingPathComponent("SlowTV2.mkv")
        for url in [first, second] { try Data([0]).write(to: url) }
        MediaTools.subtitleTracksByFile[second.lastPathComponent] = [
            MediaTrack(index: 4, language: "ru", title: "Russian", codec: "subrip"),
            MediaTrack(index: 5, language: "en", title: "English", codec: "subrip")
        ]
        MediaTools.audioByFilename[second.lastPathComponent] = [
            MediaTrack(index: 1, language: "ru", title: "Russian", codec: "aac"),
            MediaTrack(index: 2, language: "en", title: "English", codec: "aac")
        ]
        defer {
            store.shutdown()
            UPnP.delayNextLoad = false
            MediaTools.audioByFilename[second.lastPathComponent] = nil
            MediaTools.subtitleTracksByFile[second.lastPathComponent] = nil
        }
        store.add([first, second])
        try await until("two series entries ready") { store.items.count == 2 }
        let firstID = store.items[0].id, secondID = store.items[1].id
        store.preferences.resumeRewind = .tenSeconds
        store.setSubtitlesEnabled(true, for: secondID)
        store.device = UPnP.receiver
        func startSlowEpisode() async throws {
            UPnP.actual = RendererStatus(state: "NO_MEDIA_PRESENT", position: nil, duration: nil, uri: nil)
            store.preferences.subtitleLanguage = "ru"
            store.item(secondID)?.position = 34
            store.play(firstID)
            try await until("preceding episode playing") { store.phase == .playing && store.currentID == firstID }
            UPnP.delayNextLoad = true
            UPnP.actual.state = "STOPPED"
            UPnP.actual.position = 100
            try await until("next episode published while Play acknowledgment is pending") {
                store.loadingRequest?.nextEpisode != nil && store.currentID == secondID && store.hosted?.url == UPnP.actual.uri
            }
        }
        try await startSlowEpisode()
        store.preferences.subtitleLanguage = "en"
        try await until("updated captions after slow automatic start", seconds: 7) {
            store.phase == .playing && store.hosted?.source.subtitles == .embedded(5) && UPnP.actual.position == 34
        }
        try expect(store.currentID == secondID && store.item(secondID)?.subtitleIndex == nil &&
                   store.confirmedPosition == 34 && !store.requiresTakeover, "automatic handoff kept title, bookmark and ownership")
        store.stopPlayback()
        await store.commandTail?.value
        try await startSlowEpisode()
        store.selection = secondID
        store.selectAudio(2)
        store.preferences.subtitleLanguage = "en"
        try await until("late audio and subtitle changes share the current episode", seconds: 7) {
            store.phase == .playing && store.hosted?.source.selectedAudioIndex == 2 &&
                store.hosted?.source.subtitles == .embedded(5) && UPnP.actual.position == 34
        }
        store.stopPlayback()
        await store.commandTail?.value
        try await startSlowEpisode()
        store.preferences.subtitleLanguage = "en"
        let before = UPnP.commands
        let foreign = URL(string: "http://127.0.0.1/foreign-series")!
        UPnP.actual = RendererStatus(state: "PLAYING", position: 9, duration: 100, uri: foreign)
        try await until("late preference leaves another programme alone", seconds: 5) { store.hosted == nil }
        try expect(UPnP.actual.uri == foreign && UPnP.commands == before && !store.requiresTakeover,
                   "a late preference cannot seek, stop or replace another receiver programme")
        print("PASS changing subtitle and audio preferences during automatic Load/Play preserves the bookmark and respects a foreign URI")
    }
}
