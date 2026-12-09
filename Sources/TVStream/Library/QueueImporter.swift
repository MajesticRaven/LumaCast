import Foundation
import UniformTypeIdentifiers

enum QueueImporter {
    static let videoTypes = [.movie] + SeriesDirectoryMonitor.videoExtensions.sorted().compactMap { UTType(filenameExtension: $0) }

    static func acceptsFile(_ url: URL) -> Bool {
        guard url.isFileURL, (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return false }
        return SeriesDirectoryMonitor.acceptsVideo(url)
    }

    // Run file enumeration and bookmark creation off the main actor. Cancellation
    // propagates from removing the destination folder or terminating the application.
    static func load(_ inputs: [URL]) async -> [QueueItem] {
        var rows: [QueueItem] = []
        var identities = ManualFileMonitor.ImportIdentities()
        var seen = Set<String>()
        for input in inputs where input.isFileURL {
            guard !Task.isCancelled else { return [] }
            // A downloaded HLS movie is a package of segments, not a series folder.
            guard input.pathExtension.lowercased() != "movpkg" else { continue }
            let access = FileAccess(input)
            defer { withExtendedLifetime(access) {} }
            let isDirectory = (try? input.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            let files = isDirectory ? videos(in: input) : (acceptsFile(input) ? [input] : [])
            for file in files {
                guard !Task.isCancelled else { return [] }
                if seen.insert(file.standardizedFileURL.path).inserted {
                    let revision = identities.revision(at: file)
                    rows.append(QueueItem(id: UUID(), url: file, info: nil, position: 0,
                                          bookmark: FileAccess.makeBookmark(file), fileID: revision.identity, modificationStamp: revision.stamp))
                }
            }
        }
        return rows
    }

    private static func videos(in folder: URL) -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey]
        guard let entries = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                                                           options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var files: [URL] = []
        var types = VideoExtensionFilter()
        for case let url as URL in entries {
            guard !Task.isCancelled else { return [] }
            if (try? url.resourceValues(forKeys: keys).isRegularFile) == true, types.accepts(url) {
                files.append(url)
            }
        }
        return files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }
}
