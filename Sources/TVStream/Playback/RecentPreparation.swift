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

    private var validation: Task<Bool, Never>?

    @discardableResult
    func remember(_ film: HostedFilm) -> Task<Bool, Never>? {
        let source = film.source
        guard let settings = source.preparationSettings, source.media.url != settings.url,
              source.preparedRevision != nil, source.sourceRevision != nil else { return nil }
        clear()
        let url = source.media.url
        let check = Task.detached { [availableDiskBytes, byteLimit] in
            guard (availableDiskBytes(url) ?? 0) >= 8 * 1_024 * 1_024 * 1_024,
                  let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = (attributes[.size] as? NSNumber)?.int64Value else { return false }
            return size > 0 && size <= byteLimit
        }
        validation = check
        entry = Entry(episodeID: film.id, source: source, device: film.device, settings: settings, expiresAt: .now + lifetime)
        expiry = Task { [weak self, lifetime] in
            if await check.value {
                do { try await Task.sleep(for: lifetime) } catch { return }
            }
            if !Task.isCancelled { self?.clear() }
        }
        return check
    }

    func take(for settings: PlayerStore.PreparationSettings?, device: RendererDevice, requiresCompatibility: Bool = false) async -> FullFilm? {
        guard let entry, let validation, entry.settings == settings, entry.device == device,
              !requiresCompatibility || entry.source.isSamsungCompatibilityCopy else { return nil }
        let url = entry.source.media.url
        let free = await Task.detached { [availableDiskBytes] in availableDiskBytes(url) ?? 0 }.value
        let valid = await validation.value
        guard !Task.isCancelled, self.validation == validation else { return nil }
        clear()
        guard valid, .now < entry.expiresAt, free >= 8 * 1_024 * 1_024 * 1_024,
              await entry.source.hasCurrentFiles(for: entry.settings) else { return nil }
        return entry.source
    }

    func clear() {
        validation?.cancel()
        validation = nil
        expiry?.cancel()
        expiry = nil
        entry = nil
    }

    func discard(removedEpisodes: Set<UUID>) {
        if let entry, removedEpisodes.contains(entry.episodeID) { clear() }
    }

    deinit { expiry?.cancel() }
}
