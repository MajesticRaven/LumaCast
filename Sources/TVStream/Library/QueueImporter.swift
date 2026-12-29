import Foundation
import UniformTypeIdentifiers

enum QueueImporter {
    static let videoTypes = [.movie] + SeriesDirectoryMonitor.videoExtensions.sorted().compactMap { UTType(filenameExtension: $0) }

    static func acceptsFile(_ url: URL) -> Bool {
        guard url.isFileURL, FileManager.default.isReadableFile(atPath: url.path),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return false }
        return SeriesDirectoryMonitor.acceptsVideo(url)
    }

    struct Report {
        let added: Int
        let duplicates: [String]
        let unsupported: [String]
        let missing: [String]
        let unreadable: [String]
        let text: String
        var hasIssues: Bool { !text.isEmpty }

        init(added: Int, duplicates: [String], unsupported: [String], missing: [String], unreadable: [String]) {
            self.added = added
            self.duplicates = duplicates
            self.unsupported = unsupported
            self.missing = missing
            self.unreadable = unreadable
            guard !duplicates.isEmpty || !unsupported.isEmpty || !missing.isEmpty || !unreadable.isEmpty else {
                text = ""
                return
            }
            var lines = [L10n.text("Added \(added) videos.")]
            for (name, files) in [(L10n.text("Duplicates"), duplicates), (L10n.text("Unsupported"), unsupported),
                                  (L10n.text("Missing"), missing), (L10n.text("Unreadable"), unreadable)] where !files.isEmpty {
                lines.append("\(name) (\(files.count)) · " + files.joined(separator: ", "))
            }
            text = lines.joined(separator: "\n")
        }
    }

    // Keep the relative path alongside the candidate until the current
    // destination has been checked for duplicates.
    fileprivate struct Entry {
        let path: String
        let relative: String
        let root: String?

        var basename: String { (relative as NSString).lastPathComponent }
        var parent: String { root ?? (path as NSString).deletingLastPathComponent }
    }

    struct Batch {
        fileprivate(set) var rows: [QueueItem] = []
        fileprivate var candidates: [Entry] = []
        fileprivate var directories = Set<String>()
        fileprivate var duplicates: [Entry] = []
        fileprivate var unsupported: [Entry] = []
        fileprivate var missing: [Entry] = []
        fileprivate var unreadable: [Entry] = []

        fileprivate mutating func record(_ error: Error, at entry: Entry) {
            if missing.isEmpty && unreadable.isEmpty {
                RuntimeLog.shared.record("library.import", code: (error as NSError).code)
            }
            let code = (error as? CocoaError)?.code
            if code == .fileReadNoSuchFile || code == .fileNoSuchFile { missing.append(entry) }
            else { unreadable.append(entry) }
        }

        func excluding(_ existing: [QueueItem]) -> (rows: [QueueItem], report: Report) {
            var paths = Set(rows.isEmpty ? [] : existing.map { $0.url.standardizedFileURL.path })
            var repeated = duplicates
            var fresh: [QueueItem] = []
            for (row, entry) in zip(rows, candidates) {
                if paths.insert(entry.path).inserted { fresh.append(row) }
                else { repeated.append(entry) }
            }
            let report = makeReport(added: fresh.count, repeated: repeated)
            return (fresh, report)
        }

        private func makeReport(added: Int, repeated: [Entry]) -> Report {
            // All paths ending in the same name share a display base. A
            // direct selection can otherwise expand to a directory entry's
            // exact label, even though their initial relative names differ.
            func commonParent(_ first: String, _ second: String) -> String {
                var parent = first
                while parent != second && parent != "/" && !parent.isEmpty && !second.hasPrefix(parent + "/") {
                    parent = (parent as NSString).deletingLastPathComponent
                }
                return parent
            }
            var folderBase: String?
            if directories.count > 1 {
                for directory in directories {
                    let parent = (directory as NSString).deletingLastPathComponent
                    folderBase = folderBase.map { commonParent($0, parent) } ?? parent
                }
            }
            var bases: [String: String] = [:]
            func include(_ entry: Entry) {
                let key = entry.basename
                let base = entry.root == nil ? entry.parent : folderBase ?? entry.parent
                bases[key] = bases[key].map { commonParent($0, base) } ?? base
            }
            for entries in [repeated, unsupported, missing, unreadable] {
                for entry in entries { include(entry) }
            }
            // Keep the remaining failures identifiable as siblings recover.
            if !bases.isEmpty {
                for entry in candidates where bases[entry.basename] != nil { include(entry) }
            }
            func name(_ entry: Entry) -> String {
                let parent = entry.parent
                guard let base = bases[entry.basename], base != parent else { return entry.relative }
                let prefix = parent.dropFirst(base == "/" ? 1 : base.count + 1)
                return prefix + "/" + entry.relative
            }
            return Report(added: added, duplicates: repeated.map(name), unsupported: unsupported.map(name),
                          missing: missing.map(name), unreadable: unreadable.map(name))
        }
    }

    static func load(_ inputs: [URL]) async -> Batch {
        enumerate(inputs)
    }

    private static func enumerate(_ inputs: [URL]) -> Batch {
        var batch = Batch()
        var seen = Set<String>()
        var identities = ManualFileMonitor.ImportIdentities()
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isReadableKey]
        var types = VideoExtensionFilter()
        for var input in inputs {
            if Task.isCancelled { break }
            // A retry can reuse a URL whose cached isReadable predates chmod.
            input.removeAllCachedResourceValues()
            var prefix: String?
            var root: String?
            func entry(_ url: URL) -> Entry {
                let path = url.path
                let relative = prefix.flatMap { path.hasPrefix($0) ? String(path.dropFirst($0.count)) : nil }
                return Entry(path: url.standardizedFileURL.path, relative: relative ?? url.lastPathComponent,
                             root: relative == nil ? nil : root)
            }
            guard input.isFileURL, input.pathExtension.lowercased() != "movpkg" else {
                batch.unsupported.append(entry(input))
                continue
            }
            let access = FileAccess(input)
            defer { withExtendedLifetime(access) {} }
            var files = [input]
            do {
                if try input.resourceValues(forKeys: keys).isDirectory == true {
                    let path = input.standardizedFileURL.path
                    batch.directories.insert(path)
                    root = path
                    guard let entries = FileManager.default.enumerator(at: input, includingPropertiesForKeys: Array(keys),
                            options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { url, error in
                                batch.record(error, at: entry(url))
                                return !Task.isCancelled
                            }) else { batch.unreadable.append(entry(input)); continue }
                    files = []
                    for case let file as URL in entries {
                        if Task.isCancelled { break }
                        // Match Foundation's spelling of the enumerated root
                        // (e.g. /private/tmp instead of /tmp), including errors.
                        if prefix == nil {
                            let parent = file.deletingLastPathComponent().path
                            prefix = parent.hasSuffix("/") ? parent : parent + "/"
                        }
                        files.append(file)
                    }
                    files.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                }
            } catch {
                // A missing file can't be standardized through a root alias
                // such as /private/tmp. Its containing folder still can.
                let parent = input.deletingLastPathComponent().standardizedFileURL
                let name = input.lastPathComponent
                let path = parent.appendingPathComponent(name, isDirectory: false).path
                batch.record(error, at: Entry(path: path, relative: name, root: nil))
                continue
            }
            for file in files {
                if Task.isCancelled { break }
                do {
                    let values = try file.resourceValues(forKeys: keys)
                    if values.isDirectory == true { continue }
                    guard values.isRegularFile == true, types.accepts(file) else {
                        batch.unsupported.append(entry(file))
                        continue
                    }
                    guard values.isReadable != false else { batch.unreadable.append(entry(file)); continue }
                } catch { batch.record(error, at: entry(file)); continue }
                let candidate = entry(file)
                guard seen.insert(candidate.path).inserted else {
                    batch.duplicates.append(candidate)
                    continue
                }
                let revision = identities.revision(at: file)
                batch.candidates.append(candidate)
                batch.rows.append(QueueItem(id: UUID(), url: file, info: nil, position: 0,
                                            bookmark: FileAccess.makeBookmark(file), fileID: revision.identity,
                                            modificationStamp: revision.stamp))
            }
        }
        return batch
    }
}
