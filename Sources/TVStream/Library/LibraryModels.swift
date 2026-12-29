import Foundation

struct SubtitleAttachment: Codable {
    var url: URL
    var bookmark: Data?
    var revision: String?
    // Decoding restores the path, but the live security grant must be reopened on use.
    var needsBookmarkResolution = true
    private enum CodingKeys: String, CodingKey { case url, bookmark }

    init(url: URL, bookmark: Data?) {
        self.url = url
        self.bookmark = bookmark
        needsBookmarkResolution = false
    }
}

struct SeriesFolder: Identifiable, Codable {
    let id: UUID
    var name: String
    var parentID: UUID?
    var directoryURL: URL?
    var bookmark: Data?
    var rootIdentity: LinkedRootIdentity? = nil
    var initialHistorySource: UUID? = nil
}

extension SeriesFolder {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        parentID = try values.decodeIfPresent(UUID.self, forKey: .parentID)
        directoryURL = try values.decodeIfPresent(URL.self, forKey: .directoryURL)
        bookmark = try values.decodeIfPresent(Data.self, forKey: .bookmark)
        // Losing an optional filesystem identity must leave the folder and its history intact.
        rootIdentity = try? values.decode(LinkedRootIdentity.self, forKey: .rootIdentity)
        initialHistorySource = try? values.decode(UUID.self, forKey: .initialHistorySource)
    }
}

// The receiver updates a single timestamp while the native table holds a value
// snapshot of the queue. Share this scalar to avoid copying an entire season on every tick.
@propertyWrapper
final class ResumePosition {
    var wrappedValue: Double
    init(wrappedValue: Double) { self.wrappedValue = wrappedValue }
}

struct QueueItem: Identifiable {
    static let defaultSubtitlesEnabled = false

    let id: UUID
    var url: URL
    var title: String { url.deletingPathExtension().lastPathComponent }
    // The list can read a duration without loading tracks or decoding HDR frames.
    // Invalidating the full metadata also invalidates this lighter result.
    enum Availability { case available, missing, offline }
    var availability = Availability.available
    var listDuration: Double? = nil
    var info: MediaInfo? {
        didSet { listDuration = nil }
    }
    @ResumePosition var position: Double
    var bookmark: Data?
    var externalSubtitle: SubtitleAttachment?
    var subtitlesEnabled = Self.defaultSubtitlesEnabled
    var subtitleIndex: Int?
    var fileID: String?
    var modificationStamp: String?
    var audioIndex: Int?
    var wantsRemux: Bool = false
    var explicitAutomaticAudio = false
    var watched = false
    var needsBookmarkResolution = false

    var inheritsFolderAudio: Bool { audioIndex == nil && !explicitAutomaticAudio }
}

struct AudioChoice: Identifiable {
    let id: Int
    let title: String
}
