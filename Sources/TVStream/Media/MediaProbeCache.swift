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
    // Older duration-only records and full MediaInfo plists share the duration field.
    // A validated header lets track menus and full probes reuse the first ffprobe run.
    private struct DurationRecord: Codable {
        let duration: Double
        let header: Data?
    }

    enum Probe: Sendable {
        case full(MediaInfo)
        case header(Data)
    }

    init(directory: URL) { self.directory = directory }

    private func location(_ revision: String) -> URL {
        // Earlier headers could cache a guessed duration for elementary streams.
        // Keep using this bounded directory so obsolete entries age out normally.
        let digest = SHA256.hash(data: Data(("header2:" + revision).utf8))
        let digits = Array("0123456789abcdef".utf8)
        var hex = [UInt8]()
        hex.reserveCapacity(64)
        for byte in digest {
            hex.append(digits[Int(byte >> 4)])
            hex.append(digits[Int(byte & 15)])
        }
        let filename = String(decoding: hex, as: UTF8.self)
        return directory.appendingPathComponent(filename + ".plist")
    }

    private func data(for revision: String) -> Data? {
        let file = location(revision)
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= Self.maximumBytes else { return nil }
        return try? Data(contentsOf: file)
    }

    func readProbe(_ revision: String) -> Probe? {
        guard let data = data(for: revision) else { return nil }
        let decoder = PropertyListDecoder()
        if let info = try? decoder.decode(MediaInfo.self, from: data),
           info.duration.isFinite, info.duration >= 0, info.timelineStart.isFinite,
           info.subtitleTracks.allSatisfy({ $0.subtitleRoles != nil }) { return .full(info) }
        guard let header = try? decoder.decode(DurationRecord.self, from: data).header else { return nil }
        return .header(header)
    }

    func readDuration(_ revision: String) -> Double? {
        guard let data = data(for: revision),
              let value = try? PropertyListDecoder().decode(DurationRecord.self, from: data).duration,
              value.isFinite, value >= 0 else { return nil }
        return value
    }

    func storeDuration(_ duration: Double, revision: String, header: Data? = nil) {
        // A full probe can finish while the list's header read is running.
        // Never downgrade it. Allow a track scan to upgrade a legacy duration.
        if let header, header.count <= Self.maximumBytes {
            if case .full = readProbe(revision) { return }
            if write(DurationRecord(duration: duration, header: header), revision: revision) { return }
        }
        guard readDuration(revision) == nil else { return }
        write(DurationRecord(duration: duration, header: nil), revision: revision)
    }

    func store(_ info: MediaInfo, revision: String) { write(info, revision: revision) }

    @discardableResult
    private func write(_ record: some Encodable, revision: String) -> Bool {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(record), data.count <= Self.maximumBytes else { return false }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: location(revision), options: .atomic)
        } catch { return false }
        writesUntilTrim -= 1
        if writesUntilTrim == 0 {
            writesUntilTrim = 16
            trim(using: fm)
        }
        return true
    }

    private func trim(using fm: FileManager) {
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
