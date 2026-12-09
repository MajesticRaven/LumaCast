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
                            progress: (@Sendable (Double) -> Void)? = nil) async throws -> Data {
        let space = EncodingDiskSpace(directory: output.deletingLastPathComponent())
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
            let command = ["-y"] + arguments + options + [output.path] + videoHashOutput
            progress?(0)
            return try await ToolCommand.run(tool, command, hashOutput: !videoHashOutput.isEmpty) { line in
                if line.hasPrefix("progress=") { try space.checkIfDue() }
                else if line.hasPrefix("out_time_us="), let time = Double(line.dropFirst(12)), duration > 0 {
                    progress?(min(0.98, max(0, time / 1_000_000 / duration)))
                }
            }
        }
        if mov, let bytes = indexReservation, Int64(bytes) <= (spareBytes ?? .max) {
            do { return try await write(reserving: bytes) }
            catch is InsufficientMovieIndex {
                try Task.checkCancellation()
                try FileManager.default.removeItem(at: output)
                try space.check(estimatedOutputBytes: estimatedOutputBytes)
            }
        }
        return try await write(reserving: nil)
    }
}

/// After the preflight check, only the encoder's serial progress reader accesses this object.
private final class EncodingDiskSpace: @unchecked Sendable {
    let directory: URL
    private var nextCheck = ContinuousClock.now

    init(directory: URL) { self.directory = directory }

    func checkIfDue() throws {
        if ContinuousClock.now >= nextCheck { try check() }
    }

    @discardableResult
    func check(estimatedOutputBytes: Int64 = 0) throws -> Int64? {
        let disk = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
        nextCheck = .now + .seconds(1)
        if let bytes = (disk[.systemFreeSize] as? NSNumber)?.int64Value {
            let reserve: Int64 = 256 * 1_024 * 1_024
            guard bytes >= reserve else {
                throw MediaFailure(L10n.text("There is less than 256 MB of free space. Free up space to prepare the video."))
            }
            if estimatedOutputBytes > bytes - reserve {
                let size = estimatedOutputBytes.formatted(.byteCount(style: .file).locale(InterfaceLanguage.active.locale))
                throw MediaFailure(L10n.text("The temporary copy needs about \(size). Free up space on your Mac."))
            }
            return bytes - reserve - estimatedOutputBytes
        }
        return nil
    }
}
