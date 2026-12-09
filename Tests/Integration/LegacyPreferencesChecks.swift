import Foundation

extension SessionChecks {
    static func checkLegacyPlaybackPreferences(in root: URL) async throws {
        let state = root.appendingPathComponent("legacy-viewing-preferences.json")
        let queue = PlayerStore.rootQueue.uuidString
        let folder = UUID(), first = UUID(), episode = UUID(), watched = UUID()
        let inputs = ["legacy-main", "legacy-episode", "legacy-watched"].map { root.appendingPathComponent($0 + ".mp4") }
        for url in inputs { try Data([1]).write(to: url) }
        let languages = ["en", "de", "de"]
        for (index, url) in inputs.enumerated() {
            MediaTools.audioByFilename[url.lastPathComponent] = [MediaTrack(index: index + 1, language: languages[index],
                                                                            title: languages[index], codec: "aac")]
        }
        defer { for url in inputs { MediaTools.audioByFilename.removeValue(forKey: url.lastPathComponent) } }
        let srt = root.appendingPathComponent("legacy-watched.srt")
        try Data("1\n00:00:00,000 --> 00:00:01,000\nCaption\n".utf8).write(to: srt)
        let manifest: [String: Any] = [
            "revision": UUID().uuidString, "folders": [["id": folder.uuidString, "name": "Season"]],
            "folderPlaybackSettings": [queue, ["quality": "hd1080"], folder.uuidString, ["quality": "uhd4K", "audioLanguage": "de"]] as [Any],
            "resumes": [queue, ["itemID": first.uuidString, "seconds": 8], folder.uuidString,
                        ["itemID": episode.uuidString, "seconds": 31]] as [Any],
            "items": [
                ["id": first.uuidString, "url": inputs[0].absoluteString, "position": 8, "upscaleTarget": "uhd4K"],
                ["id": episode.uuidString, "url": inputs[1].absoluteString, "position": 31,
                 "folderID": folder.uuidString, "audioIndex": 2, "subtitlesEnabled": true, "upscaleTarget": "hd1080"],
                ["id": watched.uuidString, "url": inputs[2].absoluteString, "position": 0, "watched": true,
                 "folderID": folder.uuidString, "upscaleTarget": "original", "explicitOriginalQuality": true,
                 "subtitlesEnabled": false, "externalSubtitle": ["url": srt.absoluteString]]
            ],
            "selection": episode.uuidString, "selectedFolderID": folder.uuidString, "autoNext": false
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: state)
        let store = PlayerStore(libraryURL: state)
        defer { store.shutdown() }
        try expect(store.preferences == PlaybackPreferences(nextEpisode: .stop),
                   "an existing disabled auto-next setting survives the upgrade")
        try expect(store.resumeItem(in: nil)?.position == 8 && store.resumeItem(in: folder)?.position == 31 &&
                   store.selectedFolderID == folder && store.selection == episode, "preserve both folders' bookmarks and selection")
        try expect(store.item(watched)?.watched == true && store.item(watched)?.externalSubtitle?.url == srt &&
                   store.item(watched)?.subtitlesEnabled == false && store.item(episode)?.subtitlesEnabled == true &&
                   store.item(episode)?.audioIndex == 2 && store.folderPlaybackSettings[folder]?.audioLanguage == "de",
                   "preserve watched state, attachment and audio preferences")
        UPnP.actual = RendererStatus(state: "STOPPED", position: 0, duration: 100, uri: nil)
        store.selectDevice(UPnP.receiver)
        let fallbackCopies = MediaTools.samsungCopyCount
        for (id, index, bookmark) in [(first, 0, 8.0), (episode, 1, 31.0)] {
            let previous = MediaTools.subtitleRequests.count
            store.resumePlayback(in: index == 0 ? nil : folder)
            try await until("resume legacy item at original size") {
                store.currentID == id && store.phase == .playing && UPnP.actual.position == bookmark
            }
            guard let media = store.hosted?.prepared else { throw CheckError.failure("missing published media") }
            try expect(media.url == inputs[index] && !media.isRemuxed && media.mediaInfo.width == 640 && media.mediaInfo.height == 480 &&
                       MediaTools.subtitleRequests.count == previous + 1 && MediaTools.samsungCopyCount == fallbackCopies,
                       "legacy quality alone only takes the normal passthrough path once")
        }
        store.shutdown()
        func keys(in value: Any) -> Set<String> {
            if let dict = value as? [String: Any] {
                return dict.values.reduce(into: Set(dict.keys)) { $0.formUnion(keys(in: $1)) }
            }
            return (value as? [Any] ?? []).reduce(into: Set<String>()) { $0.formUnion(keys(in: $1)) }
        }
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: state))
        try expect(keys(in: saved).isDisjoint(with: ["quality", "upscaleTarget", "explicitOriginalQuality"]),
                   "the migrated primary manifest drops obsolete video settings at all levels")
        let reopened = PlayerStore(libraryURL: state)
        defer { reopened.shutdown() }
        try expect(reopened.item(watched)?.watched == true && reopened.item(watched)?.externalSubtitle?.url == srt &&
                   reopened.resumeItem(in: folder)?.position == 31 && reopened.item(episode)?.audioIndex == 2 &&
                   reopened.item(episode)?.subtitlesEnabled == true && reopened.item(episode)?.subtitleIndex == nil &&
                   reopened.folderPlaybackSettings[folder]?.audioLanguage == "de",
                   "migration survives a second launch")
        print("PASS legacy library migration preserves audio, captions, watched flags and folder bookmarks; original-size playback and clean manifest")
    }

    static func checkPlaybackPreferencePersistence(in root: URL) throws {
        let path = root.appendingPathComponent("viewing-preferences.json")
        let store = PlayerStore(libraryURL: path)
        try expect(store.preferences == PlaybackPreferences(), "fresh library uses the original playback defaults")
        guard let first = store.createFolder(named: "First"), let second = store.createFolder(named: "Second") else {
            throw CheckError.failure("missing preference fixtures")
        }
        let global = PlaybackPreferences(subtitleLanguage: "uk", resumeRewind: .tenSeconds, nextEpisode: .afterCountdown,
                                         keepAwake: .whileStreaming, watchedRule: .lastTwoMinutes)
        let custom = FolderPlaybackSettings(audioLanguage: "en", subtitleLanguage: "ru", nextEpisode: .stop)
        store.preferences = global
        store.setFolderSettings(custom, in: first)
        store.shutdown()

        let reopened = PlayerStore(libraryURL: path)
        try expect(reopened.preferences == global && reopened.folderPlaybackSettings[first] == custom &&
                   reopened.nextEpisodeMode(in: first) == .stop && reopened.nextEpisodeMode(in: second) == .afterCountdown,
                   "all global choices and the independent series override survive restart")
        reopened.setFolderSettings(.init(), in: first)
        try expect(reopened.folderPlaybackSettings[first] == nil && reopened.nextEpisodeMode(in: first) == .afterCountdown,
                   "resetting the series restores inheritance without keeping an empty override")
        reopened.shutdown()

        guard var json = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any],
              var preferences = json["preferences"] as? [String: Any] else { throw CheckError.failure("missing saved preferences") }
        preferences["watchedRule"] = "unknownFutureOption"
        preferences.removeValue(forKey: "resumeRewind")
        json["preferences"] = preferences
        try JSONSerialization.data(withJSONObject: json).write(to: path, options: .atomic)
        let partial = PlayerStore(libraryURL: path)
        try expect(partial.folders.count == 2 && partial.preferences.keepAwake == .whileStreaming &&
                   partial.preferences.nextEpisode == .afterCountdown && partial.preferences.subtitleLanguage == "uk" &&
                   partial.preferences.watchedRule == .atEnd && partial.preferences.resumeRewind == .exact,
                   "a missing or unknown option falls back independently of the other preferences and folders")
        partial.shutdown()
        json.removeValue(forKey: "preferences")
        json["autoNext"] = true
        try JSONSerialization.data(withJSONObject: json).write(to: path, options: .atomic)
        let legacy = PlayerStore(libraryURL: path)
        try expect(legacy.preferences == PlaybackPreferences(), "an existing enabled auto-next setting migrates to immediate")
        legacy.shutdown()
        print("PASS playback defaults, global and per-folder persistence, inheritance, migration and partial preference recovery")
    }
}
