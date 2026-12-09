import Darwin
import Foundation
import os

/// DLNA normal play time, in seconds relative to the advertised resource.
struct MediaTimeRange: Hashable, Sendable {
    let start: Double
    let end: Double?

    init?(_ header: String, duration: Double) {
        guard header.lowercased().hasPrefix("npt=") else { return nil }
        let bounds = header.dropFirst(4).split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = Self.seconds(bounds[0]), start < duration else { return nil }
        self.start = start
        if bounds[1].isEmpty { end = nil }
        else {
            guard let end = Self.seconds(bounds[1]), end > start, end <= duration + 0.001 else { return nil }
            self.end = min(duration, end)
        }
    }

    private static func seconds(_ field: Substring) -> Double? {
        guard !field.isEmpty, field.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 || $0 == 58 }) else { return nil }
        let parts = field.split(separator: ":", omittingEmptySubsequences: false)
        guard let last = parts.last, let first = last.utf8.first, (48...57).contains(first),
              let seconds = Double(last), seconds.isFinite else { return nil }
        if parts.count == 1 { return seconds }
        guard parts.count == 3, parts[1].count == 2, last.prefix(while: { $0 != "." }).count == 2,
              let hours = Int(parts[0]), let minutes = Int(parts[1]), minutes < 60,
              seconds < 60 else { return nil }
        return Double(hours) * 3600 + Double(minutes) * 60 + seconds
    }
}

struct TransportSlice: Sendable {
    let bytes: Range<Int64>
    let start: Double
    let end: Double
}

/// Renderers commonly probe with HEAD, then GET the exact same time range.
/// Keep only the last resolved range, tied to this open file and its revision.
final class TransportSliceCache: Sendable {
    private struct Key: Hashable, Sendable {
        let revision: String
        let range: MediaTimeRange
    }
    private let entry = OSAllocatedUnfairLock<(key: Key, slice: TransportSlice)?>(initialState: nil)
    private let pending = SharedMediaRequests<Key, TransportSlice?>()

    func resolve(revision: String, range: MediaTimeRange,
                 compute: @escaping @Sendable () async throws -> TransportSlice?) async throws -> TransportSlice? {
        let key = Key(revision: revision, range: range)
        return try await pending.value(for: key) { [self] in
            if let cached = entry.withLock({ $0 }), cached.key == key { return cached.slice }
            guard let slice = try await compute() else { return nil }
            entry.withLock { $0 = (key, slice) }
            return slice
        }
    }
}

enum TransportPacketLayout: Int, CaseIterable, Sendable {
    case ts = 188
    case m2ts = 192

    // Blu-ray prepends a four-byte arrival timestamp to each 188-byte MPEG-TS packet.
    var syncOffset: Int { self == .m2ts ? 4 : 0 }

    /// Packet spacing alone cannot distinguish playable TS video from a data-only
    /// transport. Require a program's PAT, PMT and a clear video payload start.
    static func detect(in descriptor: Int32, length: Int64) -> Self? {
        let layouts = allCases.filter { length >= $0.rawValue * 3 && length.isMultiple(of: Int64($0.rawValue)) }
        guard !layouts.isEmpty else { return nil }
        let limit = Int(min(length, 192 * 512))
        var bytes = Data(count: limit)
        let size = bytes.withUnsafeMutableBytes { buffer in
            var count: Int
            repeat { count = pread(descriptor, buffer.baseAddress, limit, 0) } while count < 0 && errno == EINTR
            return count
        }
        return layouts.first { $0.hasVideoProgram(in: bytes, size: size) }
    }

    private func hasVideoProgram(in bytes: Data, size: Int) -> Bool {
        var announcedMaps = Set<Int>()
        var videoPIDs = Set<Int>()
        for offset in stride(from: syncOffset, through: size - 188, by: rawValue) {
            guard bytes[offset] == 0x47 else { return false }
            let pid = Int(bytes[offset + 1] & 31) * 256 + Int(bytes[offset + 2])
            if videoPIDs.contains(pid), bytes[offset + 1] & 0xc0 == 0x40,
               bytes[offset + 3] & 0xd0 == 0x10 { return true }
            if pid == 0, let pat = TransportTable(bytes, packet: offset) {
                announcedMaps.formUnion(pat.programMaps)
            } else if announcedMaps.contains(pid), let pmt = TransportTable(bytes, packet: offset) {
                videoPIDs.formUnion(pmt.videoPIDs)
            }
        }
        return false
    }
}

extension PublishedMovie {
    /// ffprobe reads a short window around the requested time. Ordinary streaming only
    /// reads the file descriptor. Never use proportional byte offsets for VBR material.
    func timedSlice(_ range: MediaTimeRange) async throws -> TransportSlice? {
        guard let layout = transportLayout, let durationMilliseconds else { return nil }
        // Resolve the descriptor again so a rename during playback keeps working.
        var name = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(handle.fileDescriptor, F_GETPATH, &name) == 0 else { return nil }
        let url = URL(fileURLWithPath: String(cString: name))
        let revision = try MediaTools.fileRevision(url)
        guard stillMatches(url) else { return nil }
        return try await timeSeekCache.resolve(revision: revision, range: range) { [self] in
            try await computeSlice(range, url: url, revision: revision, duration: Double(durationMilliseconds) / 1000, layout: layout)
        }
    }

    private func stillMatches(_ url: URL) -> Bool {
        var openFile = stat(), named = stat()
        return fstat(handle.fileDescriptor, &openFile) == 0 && stat(url.path, &named) == 0 &&
            openFile.st_dev == named.st_dev && openFile.st_ino == named.st_ino && openFile.st_size == length
    }

    private func computeSlice(_ range: MediaTimeRange, url: URL, revision: String, duration: Double,
                              layout: TransportPacketLayout) async throws -> TransportSlice? {
        let info = try await MediaTools.probe(url)
        guard info.container == "MPEG-TS", info.timelineStart.isFinite, info.duration.isFinite,
              abs(info.duration - duration) <= 0.001 else { return nil }
        let ffprobe = try MediaTools.executable("ffprobe")

        struct Packet {
            let position: Int64
            let time: Double
            let key: Bool
        }
        func packets(in input: String, flags: [String], stream: String,
                     interval: String, offset: Int64 = 0) async throws -> [Packet] {
            let data = try await ToolCommand.run(ffprobe, ["-v", "error"] + flags + [
                "-select_streams", stream, "-read_intervals", interval, "-show_packets",
                "-show_entries", "packet=pos,pts_time,flags", "-of", "json", input], timeout: 6)
            let fields = try MediaTools.json(data)["packets"] as? [MediaTools.Fields] ?? []
            return fields.compactMap { packet in
                guard let pos = (packet["pos"] as? String).flatMap(Int64.init), pos >= 0, pos < length - offset,
                      pos.isMultiple(of: Int64(layout.rawValue)), let stamp = (packet["pts_time"] as? String).flatMap(Double.init),
                      stamp.isFinite else { return nil }
                return Packet(position: offset + pos, time: max(0, stamp - info.timelineStart),
                              key: (packet["flags"] as? String)?.contains("K") == true)
            }
        }
        func boundary(_ time: Double, after: Bool) async throws -> (offset: Int64, time: Double)? {
            if time == 0 { return (0, 0) }
            if time >= duration { return (length, duration) }
            let target = time + info.timelineStart
            let low = max(info.timelineStart, target - (after ? 2 : 12))
            let high = target + (after ? 12 : 1)
            let interval = (low == info.timelineStart ? "" : String(low)) + "%" + String(high)
            let nearby = try await packets(in: url.path, flags: MediaTools.inputFlags, stream: String(info.videoIndex), interval: interval)

            func nearestKey(in candidates: [Packet]) -> Packet? {
                candidates.lazy.filter { $0.key && (after ? $0.time >= time : $0.time <= time) }
                    .min { abs($0.time - time) < abs($1.time - time) }
            }
            if let key = nearestKey(in: nearby) {
                return try programStart(beforeKeyAt: key.position, layout: layout).map { ($0, key.time) }
            }
            if after && high >= info.timelineStart + duration { return (length, duration) }
            if !after && low == info.timelineStart { return (0, 0) }
            guard let anchor = nearby.min(by: { abs($0.time - time) < abs($1.time - time) }) else { return nil }

            // Long GOP: inspect a bounded section of the actual file around the
            // verified packet. Subfile offsets stay exact even on VBR transport.
            let budget = Int64(layout.rawValue) * 180_000
            let overlap = Int64(layout.rawValue) * 512
            let lower = anchor.position - min(anchor.position, after ? overlap : budget)
            let upper = anchor.position + min(length - anchor.position, after ? budget : overlap)
            let header = try read(at: anchor.position + Int64(layout.syncOffset), count: 4)
            guard header.count == 4, header[0] == 0x47 else { return nil }
            let pid = Int(header[1] & 31) * 256 + Int(header[2])
            let flags = ["-f", "mpegts", "-protocol_whitelist", "subfile,file", "-start", String(lower), "-end", String(upper)]
            let until = target + (after ? 60 : 2)
            let more = try await packets(in: "subfile:" + url.path, flags: flags, stream: "i:" + String(pid),
                                         interval: "%" + String(until), offset: lower)
            if let key = nearestKey(in: more) {
                return try programStart(beforeKeyAt: key.position, layout: layout).map { ($0, key.time) }
            }
            if after && upper == length && until >= info.timelineStart + duration { return (length, duration) }
            if !after && lower == 0 { return (0, 0) }
            return nil
        }
        guard let start = try await boundary(range.start, after: false) else { return nil }
        let end: (offset: Int64, time: Double)?
        if let requestedEnd = range.end { end = try await boundary(requestedEnd, after: true) }
        else { end = (length, duration) }
        guard let end, start.offset < end.offset, start.time <= range.start, start.time < end.time,
              end.time >= (range.end ?? duration), end.time <= duration, stillMatches(url),
              try MediaTools.fileRevision(url) == revision else { return nil }
        return TransportSlice(bytes: start.offset..<end.offset, start: start.time, end: end.time)
    }

    /// A fresh decoder needs the repeated PAT and PMT before the keyframe. Avoid
    /// including packets of a previous picture in the returned seek window.
    private func programStart(beforeKeyAt key: Int64, layout: TransportPacketLayout) throws -> Int64? {
        let low = max(0, key - Int64(layout.rawValue) * 512)
        let data = try read(at: low + Int64(layout.syncOffset), count: Int(key - low) + 188)
        let end = Int(key - low)
        guard end + 188 <= data.count, data[end] == 0x47,
              data[end + 1] & 0xc0 == 0x40, data[end + 3] & 0xd0 == 0x10 else { return nil }
        func pid(_ i: Int) -> Int { Int(data[i + 1] & 31) * 256 + Int(data[i + 2]) }
        let video = pid(end)
        var programMaps = Set<Int>()
        for i in stride(from: end - layout.rawValue, through: 0, by: -layout.rawValue) {
            guard data[i] == 0x47 else { return nil }
            let id = pid(i)
            // In constant-rate TS the video PID can carry PCR clock updates
            // between the program tables and the keyframe. These packets
            // contain only an adaptation field and no previous picture bytes.
            if id == video {
                guard data[i + 3] & 0x30 == 0x20, data[i + 4] == 183 else { break }
                continue
            }
            guard let table = TransportTable(data, packet: i) else { continue }
            if table.videoPIDs.contains(video) { programMaps.insert(id) }
            if id == 0 && !programMaps.isDisjoint(with: table.programMaps) { return low + Int64(i) }
        }
        return nil
    }
}

// Read single-packet PAT/PMT sections only. For other transport layouts the
// caller can still use byte ranges or the normal playback seek fallback.
private struct TransportTable {
    let data: Data
    let start: Int
    let end: Int

    init?(_ data: Data, packet: Int) {
        let limit = packet + 188
        guard data[packet + 1] & 0xc0 == 0x40, data[packet + 3] & 0xd0 == 0x10 else { return nil }
        var pointer = packet + 4
        if data[packet + 3] & 0x20 != 0 { pointer += 1 + Int(data[pointer]) }
        guard pointer < limit else { return nil }
        let start = pointer + 1 + Int(data[pointer])
        guard start + 8 <= limit, data[start] == 0 || data[start] == 2,
              data[start + 1] & 0x80 != 0, data[start + 5] & 1 == 1 else { return nil }
        let sectionLength = Int(data[start + 1] & 15) * 256 + Int(data[start + 2])
        let end = start + 3 + sectionLength - 4  // Exclude the CRC.
        guard start + 8 <= end, end + 4 <= limit else { return nil }
        self.data = data
        self.start = start
        self.end = end
    }

    private func field(at index: Int, highMask: UInt8) -> Int {
        Int(data[index] & highMask) * 256 + Int(data[index + 1])
    }

    var videoPIDs: [Int] {
        guard data[start] == 2, start + 12 <= end else { return [] }
        var pids: [Int] = []
        var entry = start + 12 + field(at: start + 10, highMask: 15)
        while entry + 5 <= end {
            let next = entry + 5 + field(at: entry + 3, highMask: 15)
            guard next <= end else { return [] }
            let type = data[entry]
            if [0x01, 0x02, 0x10, 0x1b, 0x24, 0x42, 0xea].contains(type) { pids.append(field(at: entry + 1, highMask: 31)) }
            entry = next
        }
        return pids
    }

    var programMaps: [Int] {
        guard data[start] == 0 else { return [] }
        var maps: [Int] = []
        var entry = start + 8
        while entry + 4 <= end {
            if data[entry] != 0 || data[entry + 1] != 0 { maps.append(field(at: entry + 2, highMask: 31)) }
            entry += 4
        }
        return maps
    }
}
