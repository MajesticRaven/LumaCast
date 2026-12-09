import Foundation

extension MediaTools {
    /// AVI normally supplies decode times for MPEG-4 Part 2. A packed Xvid can
    /// also place two pictures in a single AVI packet and insert an empty packet
    /// later. Unpack those pictures before asking the demuxer to generate PTS.
    static func unpackedAVIIfNeeded(_ source: URL, info: MediaInfo, ffmpeg: URL, directory: URL,
                                    fileSize: Int64, freeSpace: Int64?) async throws -> URL? {
        let input = ["-hide_banner", "-nostdin", "-loglevel", "error"] + inputFlags
        let stream = String(info.videoIndex)
        // Some encoders put their user data in codec extradata, others in the first picture.
        let header = try await ToolCommand.run(ffmpeg, input + ["-dump_attachment:" + stream, "pipe:1", "-i", source.path,
            "-map", "0:" + stream, "-c", "copy", "-frames:v", "1", "-f", "data", "pipe:1"], timeout: 30)
        let marker = Data([0, 0, 1, 0xb2] + "DivX".utf8)
        var bytes = header[...]
        var packed = false
        while let match = bytes.range(of: marker) {
            bytes = bytes[match.upperBound...]
            if bytes.prefix(128).prefix(while: { $0 >= 32 && $0 < 127 }).last == Character("p").asciiValue {
                packed = true
                break
            }
        }
        guard packed else { return nil }
        if let freeSpace, fileSize > (freeSpace - 32 * 1024 * 1024) / 2 {
            throw MediaFailure(L10n.text("Preparing this AVI needs space for about two copies of the movie. Free up space on your Mac."))
        }
        let unpacked = directory.appendingPathComponent("unpacked.avi")
        _ = try await ToolCommand.run(ffmpeg, input + ["-i", source.path, "-map", "0", "-c", "copy", "-copy_unknown",
            "-bsf:" + stream, "mpeg4_unpack_bframes", unpacked.path])
        return unpacked
    }
}
