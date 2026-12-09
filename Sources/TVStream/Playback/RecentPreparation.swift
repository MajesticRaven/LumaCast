import Foundation

/// Retains only the previous complete temporary file. A new session always gets a new HTTP listener.
@MainActor
final class RecentPreparation {
    private struct Entry {
        let episodeID: UUID
        let source: FullFilm
        let device: RendererDevice
        let settings: PlayerStore.PreparationSettings
        let expiresAt: ContinuousClock.Instant
    }

    private var entry: Entry?
    private var expiry: Task<Void, Never>?
    private let byteLimit: Int
    private let lifetime: Duration
    private let availableDiskBytes: (URL) -> Int64?

    init(byteLimit: Int = 6 * 1_024 * 1_024 * 1_024, lifetime: Duration = .seconds(300),
         availableDiskBytes: @escaping (URL) -> Int64? = { url in
             let disk = try? FileManager.default.attributesOfFileSystem(forPath: url.path)
             return (disk?[.systemFreeSize] as? NSNumber)?.int64Value
         }) {
        self.byteLimit = byteLimit
        self.lifetime = lifetime
        self.availableDiskBytes = availableDiskBytes
    }

    private func hasRoom(for url: URL) -> Bool {
        (availableDiskBytes(url) ?? 0) >= 8 * 1_024 * 1_024 * 1_024
    }

    func remember(_ film: HostedFilm) {
        let source = film.source
        guard let settings = source.preparationSettings, source.media.url != settings.url,
              source.preparedRevision != nil, source.sourceRevision != nil else {
            if let entry, !hasRoom(for: entry.source.media.url) { clear() }
            return
        }
        guard hasRoom(for: source.media.url) else { clear(); return }
        let attributes = try? FileManager.default.attributesOfItem(atPath: source.media.url.path)
        guard let size = (attributes?[.size] as? NSNumber)?.int64Value,
              size > 0, size <= byteLimit else { return }
        clear()
        entry = Entry(episodeID: film.id, source: source, device: film.device, settings: settings, expiresAt: .now + lifetime)
        expiry = Task { [weak self, lifetime] in
            do { try await Task.sleep(for: lifetime) } catch { return }
            guard !Task.isCancelled else { return }
            self?.clear()
        }
    }

    func take(for settings: PlayerStore.PreparationSettings?, device: RendererDevice, requiresCompatibility: Bool = false) -> FullFilm? {
        guard let entry else { return nil }
        guard .now < entry.expiresAt, hasRoom(for: entry.source.media.url) else { clear(); return nil }
        // Playing an unrelated original requires no temporary space. The delivery
        // path clears this entry before a request that may write a new copy.
        guard entry.settings == settings, entry.device == device,
              !requiresCompatibility || entry.source.isSamsungCompatibilityCopy else { return nil }
        clear()
        return entry.source.hasCurrentFiles(for: entry.settings) ? entry.source : nil
    }

    func clear() {
        expiry?.cancel()
        expiry = nil
        entry = nil
    }

    func discard(removedEpisodes: Set<UUID>) {
        if let entry, removedEpisodes.contains(entry.episodeID) { clear() }
    }

    deinit { expiry?.cancel() }
}
