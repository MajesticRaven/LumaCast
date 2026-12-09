import Foundation

final class FileAccess {
    let url: URL
    private let scoped: Bool
    init(_ url: URL) {
        self.url = url
        scoped = url.startAccessingSecurityScopedResource()
    }
    deinit { if scoped { url.stopAccessingSecurityScopedResource() } }

    static func isInTrash(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.pathComponents
        guard path.contains(".Trash") || path.contains(".Trashes") else { return false }
        let homeTrash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash").resolvingSymlinksInPath().pathComponents
        if url.resolvingSymlinksInPath().pathComponents.starts(with: homeTrash) { return true }
        let values = try? url.resourceValues(forKeys: [.volumeURLKey])
        guard let root = values?.volume else { return false }
        let volumeTrash = root.appendingPathComponent(".Trashes").appendingPathComponent(String(getuid())).standardizedFileURL.pathComponents
        return path.starts(with: volumeTrash)
    }

    static func canRead(_ url: URL) async -> Bool {
        let access = FileAccess(url)
        defer { withExtendedLifetime(access) {} }
        return FileManager.default.isReadableFile(atPath: url.path)
    }

    static func makeBookmark(_ url: URL) -> Data? {
        (try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess], includingResourceValuesForKeys: nil, relativeTo: nil))
            ?? (try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil))
    }

    static func resolveBookmark(url: inout URL, bookmark: inout Data?) -> Bool {
        resolvedBookmark(url: &url, bookmark: &bookmark) ?? false
    }

    // nil means that the volume or grant is unavailable and may be retried.
    static func resolvedBookmark(url: inout URL, bookmark: inout Data?) -> Bool? {
        guard let stored = bookmark else { return nil }
        var stale = false
        if let resolved = (try? URL(resolvingBookmarkData: stored, options: [.withSecurityScope, .withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale))
            ?? (try? URL(resolvingBookmarkData: stored, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale)) {
            let moved = url != resolved
            url = resolved
            if stale { bookmark = Self.makeBookmark(resolved) ?? stored }
            return moved || stale
        }
        return nil
    }
}
