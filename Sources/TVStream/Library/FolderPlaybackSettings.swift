import Foundation

struct FolderPlaybackSettings: Codable, Equatable {
    var audioLanguage: String?
    var subtitleLanguage: String?
    var nextEpisode: NextEpisodeMode?
    var audioTrack: FolderTrack?
    var subtitleTrack: FolderTrack?

    // Older containers often use ISO 639-2 bibliographic codes.
    private static let bibliographic = [
        "alb": "sq", "arm": "hy", "baq": "eu", "bur": "my", "chi": "zh",
        "cze": "cs", "dut": "nl", "fre": "fr", "geo": "ka", "ger": "de",
        "gre": "el", "ice": "is", "mac": "mk", "mao": "mi", "may": "ms",
        "per": "fa", "rum": "ro", "slo": "sk", "tib": "bo", "wel": "cy"
    ]

    static func languageCode(_ raw: String) -> String? {
        let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !tag.isEmpty, tag != "und", tag != "zxx" else { return nil }
        if let code = bibliographic[tag] { return code }
        return Locale.Language(identifier: tag).languageCode?.identifier
    }
}

extension FolderPlaybackSettings {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        audioLanguage = (try? values.decode(String.self, forKey: .audioLanguage)).flatMap(Self.languageCode)
        subtitleLanguage = (try? values.decode(String.self, forKey: .subtitleLanguage)).flatMap(Self.languageCode)
        nextEpisode = try? values.decode(NextEpisodeMode.self, forKey: .nextEpisode)
        audioTrack = try? values.decode(FolderTrack.self, forKey: .audioTrack)
        subtitleTrack = try? values.decode(FolderTrack.self, forKey: .subtitleTrack)
    }

    func audioIndex(in tracks: [MediaTrack]) -> Int? {
        if let audioTrack { return audioTrack.match(in: tracks)?.index }
        guard let audioLanguage else { return nil }
        return tracks.first { Self.languageCode($0.language) == audioLanguage }?.index
    }
}

/// A stream index is local to each file. Match a dub or caption by its metadata,
/// excluding identities that cannot distinguish two streams in the same file.
struct FolderTrack: Codable, Hashable, Sendable {
    let language: String?
    let title: String
    let roles: Set<SubtitleRole>

    init(_ track: MediaTrack) {
        language = FolderPlaybackSettings.languageCode(track.language)
        title = track.title.replacingOccurrences(of: "[", with: " ").replacingOccurrences(of: "]", with: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        roles = Set(track.subtitleRoles ?? [])
    }

    func match(in tracks: [MediaTrack]) -> MediaTrack? {
        let matches = tracks.filter { FolderTrack($0) == self }
        return matches.count == 1 ? matches.first : nil
    }
}

struct FolderTrackOptions {
    var audio: [MediaTrack] = []
    var subtitles: [MediaTrack] = []

    init(audio: [MediaTrack] = [], subtitles: [MediaTrack] = []) {
        self.audio = Self.unique(audio)
        self.subtitles = Self.unique(subtitles)
    }

    private static func unique(_ tracks: [MediaTrack]) -> [MediaTrack] {
        let groups = Dictionary(grouping: tracks, by: FolderTrack.init)
        return tracks.filter { groups[FolderTrack($0)]?.count == 1 }
    }

    mutating func intersect(_ next: FolderTrackOptions) {
        let audioKeys = Set(next.audio.map(FolderTrack.init))
        let subtitleKeys = Set(next.subtitles.map(FolderTrack.init))
        audio.removeAll { !audioKeys.contains(FolderTrack($0)) }
        subtitles.removeAll { !subtitleKeys.contains(FolderTrack($0)) }
    }
}

extension PlayerStore {
    func settings(for item: QueueItem) -> FolderPlaybackSettings {
        guard let queue = folderForItem[item.id], let settings = folderPlaybackSettings[queue] else { return .init() }
        return settings
    }

    func setFolderSettings(_ settings: FolderPlaybackSettings, in queue: UUID) {
        guard queue == Self.rootQueue || folders.contains(where: { $0.id == queue }) else { return }
        let previous = folderPlaybackSettings[queue] ?? .init()
        guard settings != previous else { return }
        folderPlaybackSettings[queue] = settings == .init() ? nil : settings
        if settings.subtitleLanguage != previous.subtitleLanguage || settings.subtitleTrack != previous.subtitleTrack {
            subtitleLanguagePreferenceChanged(in: queue)
        }
        if settings.audioLanguage != previous.audioLanguage || settings.audioTrack != previous.audioTrack {
            folderAudioPreferenceChanged(in: queue, from: previous)
        }
        if settings.nextEpisode != previous.nextEpisode { updateNextEpisodeMode() }
        scheduleSave()
    }

    func preferredSubtitleLanguage(for item: QueueItem) -> String? {
        settings(for: item).subtitleLanguage ?? preferences.subtitleLanguage
    }

    func nextEpisodeMode(in queue: UUID) -> NextEpisodeMode {
        folderPlaybackSettings[queue]?.nextEpisode ?? preferences.nextEpisode
    }

    func audioIndex(for item: QueueItem, info: MediaInfo) -> Int? {
        item.inheritsFolderAudio ? settings(for: item).audioIndex(in: info.audioTracks) : item.audioIndex
    }

    func commonTracks(in queue: UUID, ids: [UUID]) async throws -> FolderTrackOptions {
        var common: FolderTrackOptions?
        for id in ids {
            try Task.checkCancellation()
            guard folderForItem[id] == queue, let asset = await assetForReading(id), folderForItem[id] == queue else {
                throw CancellationError()
            }
            let access = FileAccess(asset.url)
            defer { withExtendedLifetime(access) {} }
            let lists = try await MediaTools.readTrackLists(asset.url)
            let tracks = FolderTrackOptions(audio: lists.audio, subtitles: lists.subtitles)
            try Task.checkCancellation()
            if common == nil { common = tracks }
            else { common?.intersect(tracks) }
            if common?.audio.isEmpty == true, common?.subtitles.isEmpty == true { break }
        }
        return common ?? .init()
    }
}
