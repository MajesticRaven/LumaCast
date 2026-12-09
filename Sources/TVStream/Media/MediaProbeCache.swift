import Foundation
import CryptoKit

// Keep the raw header of recently listed videos for a subsequent full probe.
// The small FIFO has a hard ceiling of two MiB of payload, independently of memory pressure.
actor RecentProbeHeaders {
    private var entries: [(revision: String, data: Data)] = []

    func read(_ revision: String) -> Data? { entries.first { $0.revision == revision }?.data }

    func store(_ data: Data, revision: String) {
        guard data.count <= 64 * 1024 else { return }
        entries.removeAll { $0.revision == revision }
        if entries.count == 32 { entries.removeFirst() }
        entries.append((revision, data))
    }
}

// One small binary plist per source revision avoids rewriting the whole index during
// a season import. The directory contains only evictable probe results.
actor MediaProbeDiskCache {
    private let directory: URL
    private var writesUntilTrim = 1
    private static let limit = 256
    private static let maximumBytes = 64 * 1024
    // Full MediaInfo plists also contain this field. Upgrading a revision uses the same slot.
    private struct DurationRecord: Codable { let duration: Double }

    init(directory: URL) { self.directory = directory }

    private func location(_ revision: String) -> URL {
        // Earlier headers could cache a guessed duration for elementary streams.
        // Keep using this bounded directory so obsolete entries age out normally.
        let digest = SHA256.hash(data: Data(("header2:" + revision).utf8))
        let filename = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(filename + ".plist")
    }

    private func data(for revision: String) -> Data? {
        let file = location(revision)
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= Self.maximumBytes else { return nil }
        return try? Data(contentsOf: file)
    }

    func read(_ revision: String) -> MediaInfo? {
        guard let data = data(for: revision),
              let info = try? PropertyListDecoder().decode(MediaInfo.self, from: data),
              info.subtitleTracks.allSatisfy({ $0.subtitleRoles != nil }) else { return nil }
        return info
    }

    func readDuration(_ revision: String) -> Double? {
        guard let data = data(for: revision),
              let value = try? PropertyListDecoder().decode(DurationRecord.self, from: data).duration,
              value.isFinite, value >= 0 else { return nil }
        return value
    }

    func storeDuration(_ duration: Double, revision: String) {
        // A full probe can finish while the list's header read is running.
        guard readDuration(revision) == nil else { return }
        write(DurationRecord(duration: duration), revision: revision)
    }

    func store(_ info: MediaInfo, revision: String) { write(info, revision: revision) }

    private func write(_ record: some Encodable, revision: String) {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(record), data.count <= Self.maximumBytes else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: location(revision), options: .atomic)
        } catch { return }
        writesUntilTrim -= 1
        guard writesUntilTrim == 0 else { return }
        writesUntilTrim = 16
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys),
                                                       options: [.skipsHiddenFiles]), files.count > Self.limit else { return }
        // Only remove entries this cache could have written. removeItem also
        // recursively deletes directories, even though our cache files are flat.
        let entries = files.compactMap { url -> (URL, Date)? in
            let stem = url.deletingPathExtension().lastPathComponent.utf8
            guard url.pathExtension == "plist", stem.count == 64,
                  stem.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  let attributes = try? url.resourceValues(forKeys: keys),
                  attributes.isRegularFile == true, attributes.isSymbolicLink != true else { return nil }
            return (url, attributes.contentModificationDate ?? .distantPast)
        }
        guard entries.count > Self.limit else { return }
        for (file, _) in entries.sorted(by: { $0.1 < $1.1 }).prefix(entries.count - Self.limit) {
            try? fm.removeItem(at: file)
        }
    }
}

/// Concurrent readers can request the same media analysis. Each caller
/// can leave independently. The last one to leave cancels the underlying probe.
actor SharedMediaRequests<Key: Hashable & Sendable, Value: Sendable> {
    private typealias Waiter = CheckedContinuation<Value, Error>
    private struct Request {
        let id: UUID
        let work: Task<Void, Never>
        var waiters: [UUID: Waiter]
    }
    private var requests: [Key: Request] = [:]

    func value(for key: Key, operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let caller = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { waiter in
                if requests[key] != nil {
                    requests[key]?.waiters[caller] = waiter
                    return
                }
                let id = UUID()
                let work = Task {
                    let result: Result<Value, Error>
                    do { result = .success(try await operation()) }
                    catch { result = .failure(error) }
                    guard requests[key]?.id == id,
                          let request = requests.removeValue(forKey: key) else { return }
                    for pending in request.waiters.values { pending.resume(with: result) }
                }
                requests[key] = Request(id: id, work: work, waiters: [caller: waiter])
            }
        } onCancel: {
            Task { await self.cancel(key, caller: caller) }
        }
    }

    private func cancel(_ key: Key, caller: UUID) {
        guard let waiter = requests[key]?.waiters.removeValue(forKey: caller) else { return }
        if requests[key]?.waiters.isEmpty == true { requests.removeValue(forKey: key)?.work.cancel() }
        waiter.resume(throwing: CancellationError())
    }
}
