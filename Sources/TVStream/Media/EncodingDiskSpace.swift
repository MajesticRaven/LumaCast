import Foundation

/// Emitted only for the MOV muxer's explicit insufficient-index diagnostic.
struct InsufficientMovieIndex: Error {}

extension MediaTools {
    /// Budget for sample tables without probing or counting every packet. Unusual
    /// frame rates, many tracks and long low-bitrate recordings can exceed the estimate.
    static func movieIndexReservation(duration: Double, video: Int, audio: Int, subtitles: Int, mediaBytes: Int64) -> Int? {
        guard duration.isFinite, duration > 0, video > 0, audio >= 0, subtitles >= 0, mediaBytes > 0 else { return nil }
        let header = 16_384 + 4_096 * (Double(video) + Double(audio) + Double(subtitles))
        // Each video or audio packet can need size, timing and chunk entries.
        // Subtitles usually contribute only a few samples per minute.
        let desired = header + duration * (1_280 * Double(video) + 768 * Double(audio) + 96 * Double(subtitles))
        let minimum = header + duration * (512 * Double(video) + 256 * Double(audio) + 24 * Double(subtitles))
        // Bound both the space before the first frame and overhead on small files.
        let limit = min(16 * 1_024 * 1_024, max(32 * 1_024, mediaBytes / 64))
        guard minimum <= Double(limit) else { return nil }
        return Int(min(desired, Double(limit)).rounded(.up))
    }

    @discardableResult
    static func encodeMovie(_ tool: URL, arguments: [String], output: URL, indexReservation: Int?, writeColor: Bool = false,
                            videoHashOutput: [String] = [], estimatedOutputBytes: Int64 = 0, duration: Double,
                            availableBytes: (@Sendable () throws -> Int64)? = nil,
                            progress: (@Sendable (Double) -> Void)? = nil) async throws -> Data {
        let space = EncodingDiskSpace(directory: output.deletingLastPathComponent(), availableBytes: availableBytes)
        let spareBytes = try space.check(estimatedOutputBytes: estimatedOutputBytes)
        let mov = ["mp4", "mov", "3gp", "3g2"].contains(output.pathExtension)
        func write(reserving bytes: Int?) async throws -> Data {
            try Task.checkCancellation()
            var options = [String]()
            if mov {
                if let bytes {
                    options = ["-moov_size", String(bytes)]
                    if writeColor { options += ["-movflags", "+write_colr"] }
                } else {
                    options = ["-movflags", writeColor ? "+faststart+write_colr" : "+faststart"]
                }
            }
            let replacing = FileManager.default.fileExists(atPath: output.path)
            let destination = replacing ? output.deletingLastPathComponent()
                .appendingPathComponent(UUID().uuidString).appendingPathExtension(output.pathExtension) : output
            let command = ["-y"] + arguments + options + [destination.path] + videoHashOutput
            progress?(0)
            do {
                let result = try await ToolCommand.run(tool, command, hashOutput: !videoHashOutput.isEmpty, diskSpace: space) { line in
                    if line.hasPrefix("out_time_us="), let time = Double(line.dropFirst(12)), duration > 0 {
                        progress?(min(0.98, max(0, time / 1_000_000 / duration)))
                    }
                }
                try Task.checkCancellation()
                try space.check()
                guard let size = try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
                    throw MediaFailure(L10n.text("Could not prepare the video for the TV. Check whether it opens on your Mac."))
                }
                if replacing, rename(destination.path, output.path) != 0 {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                return result
            } catch {
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
        }
        if mov, let bytes = indexReservation, Int64(bytes) <= (spareBytes ?? .max) {
            do { return try await write(reserving: bytes) }
            catch is InsufficientMovieIndex {
                try Task.checkCancellation()
                try space.check(estimatedOutputBytes: estimatedOutputBytes)
            }
        }
        return try await write(reserving: nil)
    }
}

struct EncodingDiskSpace: Sendable {
    static let reserve: Int64 = 256 * 1_024 * 1_024
    let directory: URL
    var availableBytes: (@Sendable () throws -> Int64)? = nil

    // A remux keeps roughly the original bytes. A video transcode can be
    // substantially smaller or larger, so use its target bitrate instead.
    static func estimate(source: Int64, fraction: Double = 1, duration: Double = 0, bitrate: Double = 0) -> Int64 {
        let copy = Double(max(0, source)) * (fraction.isFinite ? min(1, max(0, fraction)) : 1)
        let bytes = duration.isFinite && duration > 0 && bitrate > 0 ? duration * bitrate / 8 : copy
        guard bytes > 0 else { return 0 }
        let total = bytes * 1.02 + 1_048_576
        return total < Double(Int64.max) ? Int64(total.rounded(.up)) : .max
    }

    static func spare(available: Int64, estimatedOutputBytes: Int64) throws -> Int64 {
        let estimate = max(0, estimatedOutputBytes)
        guard available >= reserve, available - reserve >= estimate else {
            let required = min(estimate, Int64.max - reserve) + reserve
            let need = required.formatted(.byteCount(style: .file).locale(InterfaceLanguage.active.locale))
            let free = max(0, available).formatted(.byteCount(style: .file).locale(InterfaceLanguage.active.locale))
            throw MediaFailure(L10n.text("Free up disk space. About \(need) is needed including the reserve. Available space is \(free)."))
        }
        return available - reserve - estimate
    }

    @discardableResult
    func check(estimatedOutputBytes: Int64 = 0) throws -> Int64? {
        if let availableBytes {
            return try Self.spare(available: availableBytes(), estimatedOutputBytes: estimatedOutputBytes)
        }
        let disk = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
        guard let bytes = (disk[.systemFreeSize] as? NSNumber)?.int64Value else { return nil }
        return try Self.spare(available: bytes, estimatedOutputBytes: estimatedOutputBytes)
    }
}
