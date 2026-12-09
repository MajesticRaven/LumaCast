import Foundation

enum ResumeRewind: Int, Codable, CaseIterable {
    case exact = 0, fiveSeconds = 5, tenSeconds = 10

    var title: String {
        switch self {
        case .exact: return L10n.text("From where you stopped")
        case .fiveSeconds: return L10n.text("5 seconds earlier")
        case .tenSeconds: return L10n.text("10 seconds earlier")
        }
    }
}

enum NextEpisodeMode: String, Codable, CaseIterable {
    case immediately, afterCountdown, stop

    var title: String {
        switch self {
        case .immediately: return L10n.text("Immediately")
        case .afterCountdown: return L10n.text("After 10 seconds")
        case .stop: return L10n.text("Stop")
        }
    }
}

enum KeepAwakeMode: String, Codable, CaseIterable {
    case whileOpen, whileStreaming, system

    var title: String {
        switch self {
        case .whileOpen: return L10n.text("While LumaCast is open")
        case .whileStreaming: return L10n.text("Only while streaming")
        case .system: return L10n.text("Match macOS")
        }
    }
}

enum WatchedRule: String, Codable, CaseIterable {
    case atEnd, lastTwoMinutes

    var title: String {
        switch self {
        case .atEnd: return L10n.text("When the episode ends")
        case .lastTwoMinutes: return L10n.text("Also when stopping in the last 2 minutes")
        }
    }
}

struct PlaybackPreferences: Codable, Equatable {
    var subtitleLanguage: String?
    var resumeRewind: ResumeRewind = .exact
    var nextEpisode: NextEpisodeMode = .immediately
    var keepAwake: KeepAwakeMode = .whileOpen
    var watchedRule: WatchedRule = .atEnd
}

extension PlaybackPreferences {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        subtitleLanguage = (try? values.decode(String.self, forKey: .subtitleLanguage)).flatMap(FolderPlaybackSettings.languageCode)
        if let value = try? values.decode(ResumeRewind.self, forKey: .resumeRewind) { resumeRewind = value }
        if let value = try? values.decode(NextEpisodeMode.self, forKey: .nextEpisode) { nextEpisode = value }
        if let value = try? values.decode(KeepAwakeMode.self, forKey: .keepAwake) { keepAwake = value }
        if let value = try? values.decode(WatchedRule.self, forKey: .watchedRule) { watchedRule = value }
    }
}
