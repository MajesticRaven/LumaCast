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
    private var audioChoices: [(track: MediaTrack, key: FolderTrack)]
    private var subtitleChoices: [(track: MediaTrack, key: FolderTrack)]
    var audio: [MediaTrack] { audioChoices.map(\.track) }
    var subtitles: [MediaTrack] { subtitleChoices.map(\.track) }
    var isEmpty: Bool { audioChoices.isEmpty && subtitleChoices.isEmpty }

    init(audio: [MediaTrack] = [], subtitles: [MediaTrack] = []) {
        audioChoices = Self.unique(audio)
        subtitleChoices = Self.unique(subtitles)
    }

    private static func unique(_ tracks: [MediaTrack]) -> [(track: MediaTrack, key: FolderTrack)] {
        let pairs = tracks.map { (track: $0, key: FolderTrack($0)) }
        let groups = Dictionary(grouping: pairs, by: \.key)
        return pairs.filter { groups[$0.key]?.count == 1 }
    }

    mutating func intersect(_ next: FolderTrackOptions) {
        let audioKeys = Set(next.audioChoices.map(\.key))
        let subtitleKeys = Set(next.subtitleChoices.map(\.key))
        audioChoices.removeAll { !audioKeys.contains($0.key) }
        subtitleChoices.removeAll { !subtitleKeys.contains($0.key) }
    }
}

extension PlayerStore {
    func settings(for item: QueueItem) -> FolderPlaybackSettings {
        guard let queue = folderForItem[item.id], let settings = folderPlaybackSettings[queue] else { return .init() }
        return settings
    }

    func setFolderSettings(_ settings: FolderPlaybackSettings, in queue: UUID) {
        guard canEditLibrary else { return }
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

    struct CachedTracks {
        let url: URL
        let revision: String
        let options: FolderTrackOptions
    }

    struct TrackReadFailure: LocalizedError {
        let file: String
        var errorDescription: String? { L10n.text("Couldn’t read tracks from “\(file)”.") }
    }

    nonisolated private static func tracks(at url: URL, cached: CachedTracks?) async throws -> CachedTracks {
        let access = FileAccess(url)
        defer { withExtendedLifetime(access) {} }
        do {
            let revision = try MediaTools.fileRevision(url)
            if let cached, cached.url == url, cached.revision == revision { return cached }
            let lists = try await MediaTools.readTrackLists(url)
            guard try MediaTools.fileRevision(url) == revision else { throw TrackReadFailure(file: url.lastPathComponent) }
            return CachedTracks(url: url, revision: revision,
                                options: FolderTrackOptions(audio: lists.audio, subtitles: lists.subtitles))
        } catch {
            try Task.checkCancellation()
            throw TrackReadFailure(file: url.lastPathComponent)
        }
    }

    nonisolated private static func scanTracks(_ inputs: [(UUID, URL, CachedTracks?)],
                                               progress: @MainActor (Int) -> Void) async throws
        -> (FolderTrackOptions, [UUID: CachedTracks]) {
        var common: FolderTrackOptions?
        var updates: [UUID: CachedTracks] = [:]
        for (index, input) in inputs.enumerated() {
            try Task.checkCancellation()
            let (id, url, cached) = input
            let result = try await tracks(at: url, cached: cached)
            if result.revision != cached?.revision || result.url != cached?.url { updates[id] = result }
            if common == nil { common = result.options }
            else { common?.intersect(result.options) }
            if index % 20 == 0 || index == inputs.count - 1 { await progress(index + 1) }
            if common?.isEmpty == true { break }
        }
        try Task.checkCancellation()
        return (common ?? .init(), updates)
    }

    func commonTracks(in queue: UUID, ids: [UUID], progress: @MainActor (Int) -> Void = { _ in }) async throws -> FolderTrackOptions {
        let revision = trackRevisions[queue]
        var inputs: [(UUID, URL, CachedTracks?)] = []
        for id in ids {
            try Task.checkCancellation()
            guard folderForItem[id] == queue, let asset = await assetForReading(id), folderForItem[id] == queue else {
                throw CancellationError()
            }
            inputs.append((id, asset.url, trackCache[id]))
        }
        let (common, updates) = try await Self.scanTracks(inputs, progress: progress)
        try Task.checkCancellation()
        guard revision == trackRevisions[queue], !shuttingDown, !folderUnavailable(queue),
              inputs.allSatisfy({ folderForItem[$0.0] == queue && item($0.0)?.url == $0.1 }) else { throw CancellationError() }
        trackCache.merge(updates) { _, latest in latest }
        return common
    }
}
