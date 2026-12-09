import Foundation
import UniformTypeIdentifiers

struct SeriesDirectoryEntry: Equatable, Sendable {
    let url: URL
    let fileID: String?
    let modificationStamp: String
}

struct SeriesDirectorySnapshot: Equatable, Sendable {
    let files: [SeriesDirectoryEntry]
    var rootIdentity: LinkedRootIdentity? = nil
    var removedRoot = false
    var unreadableSubtrees: Set<String> = []
}

// A season often contains an SRT or an NFO for every video. Ask Launch Services
// once per unknown extension during enumeration, including negative results.
struct VideoExtensionFilter {
    private var decisions: [String: Bool] = [:]

    mutating func accepts(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if let known = decisions[ext] { return known }
        let accepted = SeriesDirectoryMonitor.acceptsVideo(extension: ext)
        decisions[ext] = accepted
        return accepted
    }
}

/// Directory notifications are hints. Snapshots contain naturally sorted readable
/// entries and identify unscanned subtrees so the library can retain their history.
/// An unavailable root delivers nil.
@MainActor
final class SeriesDirectoryMonitor {
    nonisolated static let videoExtensions = Set("mkv mk3d mp4 m4v mov qt avi divx mpg mpeg mpe m1v m2v vob ts tp trp m2t m2ts mts webm flv f4v wmv asf 3gp 3gpp 3g2 3gpp2 ogv mxf rm rmvb h264 264 h265 hevc 265 dv ivf".split(separator: " ").map(String.init))

    nonisolated static func acceptsVideo(_ url: URL) -> Bool {
        acceptsVideo(extension: url.pathExtension.lowercased())
    }

    nonisolated static func acceptsVideo(extension ext: String) -> Bool {
        guard !["iso", "m3u", "m3u8", "mpd", "mpls", "movpkg"].contains(ext) else { return false }
        return videoExtensions.contains(ext) || UTType(filenameExtension: ext)?.conforms(to: .movie) == true
    }

    private let worker: SeriesDirectoryWorker
    private var active = true

    init(url: URL, knownRoot: LinkedRootIdentity? = nil,
         legacyEpisodes: (@Sendable () -> LinkedRootIdentity.LegacyEpisodes?)? = nil, movedRoot: (@Sendable () -> URL?)? = nil,
         onMove: (@MainActor (URL) -> Void)? = nil, onChange: @escaping @MainActor (SeriesDirectorySnapshot?) -> Void) {
        worker = SeriesDirectoryWorker(root: url.standardizedFileURL, accessURL: url, knownRoot: knownRoot,
                                       loadLegacyEpisodes: legacyEpisodes, movedRoot: movedRoot)
        worker.start(onMove: { [weak self] destination in
            DispatchQueue.main.async {
                guard self?.active == true else { return }
                onMove?(destination)
            }
        }) { [weak self] snapshot in
            DispatchQueue.main.async {
                guard self?.active == true else { return }
                onChange(snapshot)
            }
        }
    }

    func refresh(afterActivation: Bool = false) {
        if active { worker.refresh(afterActivation: afterActivation) }
    }

    func stop() {
        guard active else { return }
        active = false
        worker.stop()
    }

    deinit { worker.stop() }
}
