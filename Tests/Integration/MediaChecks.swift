import Darwin
import Foundation

private struct Failed: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

@main
struct MediaChecks {
    static func run(_ directory: URL, name: String, hdr: Bool) async throws {
        let url = directory.appendingPathComponent(name + ".mkv")
        let info = try await MediaTools.probe(url)
        guard info.width == 128, info.height == 96, info.duration > 0,
              info.audioTracks.count == (hdr ? 1 : 2) else {
            throw Failed(reason: "Unexpected fixture probe results: \(info.summary)")
        }
        if hdr {
            guard info.transfer == "smpte2084", info.colorPrimaries == "bt2020",
                  info.hdr.contains("HDR10"), info.hdrMetadata.count == 2 else {
                throw Failed(reason: "Missing HDR10 mastering or light-level metadata")
            }
        }
        let original = try await MediaTools.prepare(url, info: info, includeSubtitles: true)
        guard original.url == url, !original.isRemuxed else { throw Failed(reason: "Direct source changed") }
        original.cleanup()
        guard FileManager.default.fileExists(atPath: url.path) else { throw Failed(reason: "Original was removed") }
        let selected = info.audioTracks.last!
        let prepared = try await MediaTools.prepare(url, info: info, audioIndex: selected.index, remux: true, includeSubtitles: true)
        defer { prepared.cleanup() }
        let output = try await MediaTools.probe(prepared.url)
        guard prepared.isRemuxed, output.container == "MP4", output.audioTracks.count == 1,
              output.audioTracks[0].language == "eng", output.videoCodec == info.videoCodec,
              output.audioTracks[0].codec == selected.codec, output.hdrMetadata == info.hdrMetadata else {
            throw Failed(reason: "Unexpected stream copy: \(output.summary)")
        }
        guard prepared.subtitleNotice == nil, output.subtitleTracks.map(\.codec) == (hdr ? [] : ["mov_text"]) else {
            throw Failed(reason: "Embedded text did not survive the alternate MP4 container")
        }
        if !hdr {
            let ffmpeg = try MediaTools.executable("ffmpeg")
            let roundTrip = try await MediaTools.prepare(prepared.url, info: output, remux: true, includeSubtitles: true)
            defer { roundTrip.cleanup() }
            guard roundTrip.mediaInfo.container == "MKV", roundTrip.mediaInfo.subtitleTracks.map(\.codec) == ["subrip"] else {
                throw Failed(reason: "MP4 text subtitle lost on return to Matroska")
            }
            for intermediate in [prepared.url, roundTrip.url] {
                let text = try await ToolCommand.run(ffmpeg, ["-v", "error", "-i", intermediate.path,
                    "-map", "0:s:0", "-f", "srt", "pipe:1"])
                guard String(decoding: text, as: UTF8.self).contains("Subtitle") else { throw Failed(reason: "Subtitle text lost across containers") }
            }
        }
        try FileManager.default.copyItem(at: prepared.url, to: directory.appendingPathComponent(name + ".mp4"))
        prepared.cleanup()
        guard !FileManager.default.fileExists(atPath: prepared.url.path) else { throw Failed(reason: "Cache was kept") }
        print("PASS \(name): \(info.summary) → \(output.summary)")
    }

    static func testMovieIndex(_ directory: URL) async throws {
        let source = directory.appendingPathComponent("multi.mkv")
        let ffmpeg = try MediaTools.executable("ffmpeg")
        let copy = ["-nostdin", "-v", "error", "-i", source.path, "-map", "0:v:0", "-map", "0:a:0", "-c", "copy"]
        let hash = ["-map", "0:v:0", "-map", "0:a:0", "-c", "copy", "-bsf:v", "h264_mp4toannexb",
                    "-f", "streamhash", "-hash", "sha256"]
        let original = try await ToolCommand.run(ffmpeg, ["-v", "error", "-i", source.path] + hash + ["-"])
        let expectedHashes = String(decoding: original, as: UTF8.self).split(whereSeparator: \.isNewline)
        let videoBytes = ["-map", "0:v:0", "-c", "copy", "-bsf:v", "h264_mp4toannexb", "-f", "data", "pipe:1"]
        guard let reserved = MediaTools.movieIndexReservation(duration: 258, video: 1, audio: 1, subtitles: 0, mediaBytes: 59_000_000),
              MediaTools.movieIndexReservation(duration: 1_440, video: 1, audio: 1, subtitles: 0, mediaBytes: 100 * 1_024 * 1_024) != nil,
              MediaTools.movieIndexReservation(duration: .nan, video: 1, audio: 0, subtitles: 0, mediaBytes: 1_024) == nil,
              MediaTools.movieIndexReservation(duration: 100_000, video: 1, audio: 16, subtitles: 15, mediaBytes: .max) == nil,
              MediaTools.movieIndexReservation(duration: 3_600, video: 1, audio: 0, subtitles: 0, mediaBytes: 32_768) == nil else {
            throw Failed(reason: "Unbounded MP4 front index reservation")
        }
        for budget in [reserved, 32] {
            let file = directory.appendingPathComponent("front-index-\(budget).mp4")
            // The undersized reservation fails at the trailer. The retry must
            // discard the failed pass's digest and hash the successful pass once.
            let digest = try await MediaTools.encodeMovie(ffmpeg, arguments: ["-progress", "pipe:2"] + copy,
                output: file, indexReservation: budget, writeColor: true, videoHashOutput: videoBytes, duration: 3)
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            let bytes = try Data(contentsOf: file)
            var offset = 0
            var moovOffset: Int?
            var mediaOffset: Int?
            while offset + 8 <= bytes.count {
                let size = bytes[offset..<(offset + 4)].reduce(0) { $0 * 256 + Int($1) }
                guard size >= 8, size <= bytes.count - offset else { break }
                switch String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self) {
                case "moov": moovOffset = offset
                case "mdat": mediaOffset = offset
                default: break
                }
                offset += size
            }
            let outputHash = try await ToolCommand.run(ffmpeg, ["-v", "error", "-i", file.path] + hash + ["-"])
            guard let moovOffset, let mediaOffset, moovOffset < mediaOffset,
                  budget == 32 ? mediaOffset < reserved : mediaOffset >= reserved,
                  digest.count == 32, expectedHashes.contains("0,v,SHA256=\(hex)"), outputHash == original else {
                throw Failed(reason: "Front-index MP4 lost the leading index or changed media bytes on retry")
            }
        }
        print("PASS bounded front MP4 index and forced undersized fallback, leading moov, unchanged audio/video and secondary hash")
    }

    static func testHDRLabels() throws {
        let dynamic = ["side_data_type": "HDR Dynamic Metadata SMPTE2094-40 (HDR10+)"]
        let profileCases = [(5, 0, "Dolby Vision P5"), (7, 6, "Dolby Vision P7 · основа HDR10"),
                            (8, 1, "Dolby Vision P8 · основа HDR10"), (8, 4, "Dolby Vision P8 · основа HLG"),
                            (9, 2, "Dolby Vision P9 · основа SDR")]
        for (profile, base, expected) in profileCases {
            let config: [String: Any] = ["side_data_type": "DOVI configuration record", "dv_profile": profile,
                                          "dv_level": 6, "dv_bl_signal_compatibility_id": base, "bl_present_flag": 1,
                                          "rpu_present_flag": 1, "el_present_flag": profile == 7 ? 1 : 0]
            let dv = MediaTools.classifyHDR([config], transfer: "smpte2084", primaries: "bt2020")
            guard dv.dolby, dv.name == expected, dv.config["dv_level"] == "6",
                  dv.config["rpu_present_flag"] == "1" else { throw Failed(reason: "DV detection failed: \(profile)") }
            let mixed = MediaTools.classifyHDR([config, dynamic], transfer: "smpte2084", primaries: "bt2020")
            guard mixed.dynamic, mixed.dolby, mixed.name.contains(" + HDR10+") else { throw Failed(reason: "Hybrid metadata detection failed") }
        }
        print("PASS separate DV/HDR10+ signals, HDR10/HLG/SDR base recognition")
    }

    /// Use original synthetic encoded dynamic metadata and two generated soundtracks.
    static func testDynamic(_ source: URL, directory: URL) async throws {
        let name = source.deletingPathExtension().lastPathComponent
        let info = try await MediaTools.probe(source)
        let isDV = name.hasPrefix("dv")
        let hasHDR10Plus = name.contains("hdr10plus")
        guard info.audioTracks.count == 2, info.dolbyVision == isDV, info.dynamicHDR10Plus == hasHDR10Plus,
              let language = info.audioTracks.last(where: { $0.language == "eng" }) else {
            throw Failed(reason: "Dynamic fixture missing original metadata or tracks: " + info.summary)
        }
        if isDV {
            guard info.dolbyVisionProfile != nil, info.dolbyConfiguration["rpu_present_flag"] == "1" else {
                throw Failed(reason: "DV stream configuration not read: " + name)
            }
            if info.dolbyVisionProfile == 5 {
                guard info.samsungCompatibilityIssue(audioIndex: language.index) != nil else { throw Failed(reason: "Pure DV5 incorrectly accepted on S92C") }
            } else if info.dolbyBase == 1 {
                guard info.samsungVideoMode.contains(hasHDR10Plus ? "HDR10+" : "HDR10"),
                      info.samsungCompatibilityIssue(audioIndex: language.index) == nil else {
                    throw Failed(reason: "Incorrect S92C base-layer prediction")
                }
            }
        }
        let prepared = try await MediaTools.prepare(source, info: info, audioIndex: language.index)
        defer { prepared.cleanup() }
        let output = try await MediaTools.probe(prepared.url)
        guard prepared.isRemuxed, output.audioTracks.map(\.language) == ["eng"],
              info.dolbyConfiguration == output.dolbyConfiguration, info.hdr == output.hdr,
              !isDV || output.container == info.container else {
            throw Failed(reason: "Dynamic metadata or selected track changed during remux: " + name)
        }
        let suffix = try await MediaTools.slice(prepared, at: max(0.1, prepared.duration * 0.5), duration: prepared.duration)
        defer { suffix.media.cleanup() }
        guard suffix.media.mediaInfo.dolbyConfiguration == info.dolbyConfiguration,
              suffix.media.mediaInfo.dynamicHDR10Plus == info.dynamicHDR10Plus,
              suffix.media.mediaInfo.audioTracks.map(\.language) == ["eng"] else {
            throw Failed(reason: "Seek lost dynamic metadata or the selected sound track")
        }
        try FileManager.default.copyItem(at: prepared.url, to: directory.appendingPathComponent("validated-" + source.lastPathComponent))
        print("PASS \(source.lastPathComponent) · \(info.hdr) · Samsung: \(info.samsungVideoMode) · selected English")
    }

    static func testLegacyFrameTiming(_ directory: URL) async throws {
        let ffmpeg = try MediaTools.executable("ffmpeg")
        let ffprobe = try MediaTools.executable("ffprobe")
        func frameTimes(_ url: URL, field: String) async throws -> [Double?] {
            let data = try await ToolCommand.run(ffprobe, ["-v", "error", "-select_streams", "v:0", "-show_frames",
                "-show_entries", "frame=" + field, "-of", "json", url.path])
            let frames = try MediaTools.json(data)["frames"] as? [[String: Any]] ?? []
            return frames.map { ($0[field] as? String).flatMap(Double.init) }
        }
        func digest(_ url: URL, decoded: Bool) async throws -> Data {
            var args = ["-v", "error", "-i", url.path]
            if decoded { args += ["-map", "0:v:0", "-fps_mode", "passthrough", "-c:v", "rawvideo"] }
            else { args += ["-map", "0:a:0", "-c:a", "copy"] }
            return try await ToolCommand.run(ffmpeg, args + ["-f", "hash", "-hash", "sha256", "pipe:1"])
        }
        // Native MPEG-4 emits one picture per packet. libxvid puts several
        // pictures in an AVI packet and marks them as packed in its user data.
        for encoder in ["mpeg4", "libxvid"] {
            let source = directory.appendingPathComponent("bframes-" + encoder + ".avi")
            _ = try await ToolCommand.run(ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=192x144:rate=24000/1001",
                "-f", "lavfi", "-i", "sine=sample_rate=48000", "-t", "3", "-c:v", encoder, "-bf", "2", "-vtag", "XVID",
                "-g", "30", "-q:v", "4", "-c:a", "libmp3lame", "-ac", "2", source.path])
            let info = try await MediaTools.probe(source)
            let movie = try await MediaTools.prepare(source, info: info, remux: true)
            defer { movie.cleanup() }
            let sourceTimes = try await frameTimes(source, field: "best_effort_timestamp_time")
            let resultTimes = try await frameTimes(movie.url, field: "pts_time").compactMap { $0 }
            guard resultTimes.count == sourceTimes.count, resultTimes.count >= 70,
                  let firstInput = sourceTimes.first ?? nil, let firstOutput = resultTimes.first,
                  zip(resultTimes, resultTimes.dropFirst()).allSatisfy({ $1 > $0 }) else {
                throw Failed(reason: "MP4 presentation timestamps run backwards for " + encoder)
            }
            for (input, output) in zip(sourceTimes, resultTimes) {
                if let input, abs((input - firstInput) - (output - firstOutput)) > 0.002 {
                    throw Failed(reason: "MP4 changed the display cadence for " + encoder)
                }
            }
            for decoded in [true, false] {
                let before = try await digest(source, decoded: decoded)
                let after = try await digest(movie.url, decoded: decoded)
                guard before == after else { throw Failed(reason: "Xvid remux changed decoded pictures or encoded audio") }
            }
        }
        print("PASS packed and unpacked Xvid retain display timestamps, decoded pictures and original MP3")
    }

    static func testSamsungCopy(_ directory: URL) async throws {
        let source = directory.appendingPathComponent("legacy.avi")
        let info = try await MediaTools.probe(source)
        let original = try Data(contentsOf: source)
        guard info.supportsSamsungCompatibilityCopy else { throw Failed(reason: "AVΙ/Xvid fixture is not eligible") }
        let result = try await MediaTools.samsungCompatibilityCopy(source, info: info, audioIndex: info.audioTracks.first?.index,
                                                                  externalSubtitle: directory.appendingPathComponent("removed.srt"),
                                                                  progress: { _ in })
        defer { result.cleanup() }
        let out = result.mediaInfo
        func timestamps(_ url: URL) async throws -> [Double] {
            let data = try await ToolCommand.run(MediaTools.executable("ffprobe"), ["-v", "error", "-select_streams", "v:0",
                "-show_entries", "frame=best_effort_timestamp_time", "-of", "csv=p=0", url.path])
            return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap {
                $0.split(separator: ",").first.flatMap { Double($0) }
            }
        }
        let before = try await timestamps(source), after = try await timestamps(result.url)
        guard before.count > 0, before.count == after.count, zip(before, after).allSatisfy({ abs($0 - $1) < 0.002 }),
              result.url != source, out.videoCodec == "h264", out.container == "MP4",
              out.subtitleTracks.isEmpty, result.subtitleNotice == nil,
              out.audioTracks.map(\.codec) == ["aac"], out.audioTracks.first?.channels == info.audioTracks.first?.channels,
              out.width == info.width, out.height == info.height,
              out.sampleAspectRatio == info.sampleAspectRatio, abs(out.duration - info.duration) < 0.25,
              try Data(contentsOf: source) == original else { throw Failed(reason: "Unexpected H.264/AAC copy: \(out.summary); SAR \(info.sampleAspectRatio ?? "?")→\(out.sampleAspectRatio ?? "?"), duration \(info.duration)→\(out.duration), audio \(out.audioTracks)") }
        let hdr = try await MediaTools.probe(directory.appendingPathComponent("hdr.mkv"))
        guard !hdr.supportsSamsungCompatibilityCopy else { throw Failed(reason: "HDR source was offered the legacy SDR fallback") }
        let ffmpeg = try MediaTools.executable("ffmpeg")
        let vfr = directory.appendingPathComponent("vfr.mkv")
        _ = try await ToolCommand.run(ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=160x96:rate=25", "-frames:v", "25",
            "-vf", #"settb=1/1000,setpts=N*40+mod(N\,3)*9"#, "-fps_mode:v", "passthrough", "-enc_time_base:v", "1:1000", "-c:v", "ffv1", vfr.path])
        let vfrInfo = try await MediaTools.probe(vfr)
        let copy = try await MediaTools.samsungCompatibilityCopy(vfr, info: vfrInfo, audioIndex: nil,
                                                                 externalSubtitle: nil, progress: { _ in })
        defer { copy.cleanup() }
        let vfrBefore = try await timestamps(vfr), vfrAfter = try await timestamps(copy.url)
        guard vfrBefore.count == 25, vfrAfter.count == 25, zip(vfrBefore, vfrAfter).allSatisfy({ abs($0 - $1) < 0.001 }) else {
            throw Failed(reason: "The compatibility copy changed variable frame timestamps")
        }
        let rotated = directory.appendingPathComponent("rotated.mp4")
        _ = try await ToolCommand.run(ffmpeg, ["-v", "error", "-display_rotation:v", "90", "-i", directory.appendingPathComponent("bt709.mp4").path,
            "-c", "copy", rotated.path])
        let rotatedInfo = try await MediaTools.probe(rotated)
        guard !rotatedInfo.supportsSamsungCompatibilityCopy else { throw Failed(reason: "Rotation lost on encoded copy") }
        let prores = directory.appendingPathComponent("source-hlg.mov"), contradictory = directory.appendingPathComponent("conflicting-color.mov")
        _ = try await ToolCommand.run(ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=128x96:rate=25", "-frames:v", "4",
            "-pix_fmt", "yuv422p10le", "-c:v", "prores_ks", "-bsf:v", "prores_metadata=color_primaries=bt2020:color_trc=arib-std-b67:colorspace=bt2020nc",
            prores.path])
        _ = try await ToolCommand.run(ffmpeg, ["-v", "error", "-i", prores.path, "-c", "copy", "-color_trc", "bt709",
            "-color_primaries", "bt709", "-colorspace", "bt709", "-movflags", "+write_colr", contradictory.path])
        let falseSDR = try await MediaTools.probe(contradictory)
        guard falseSDR.transfer == "bt709", falseSDR.hasComplexPresentation, !falseSDR.supportsSamsungCompatibilityCopy else {
            throw Failed(reason: "ProRes HLG pictures were described as safe SDR by their MOV container")
        }
        print("PASS Xvid/MP3 compatibility copy with verified H.264/AAC, original aspect, timing and intact source")
    }

    static func checkMPEG4Tags(_ directory: URL) async throws {
        let ffmpeg = try MediaTools.executable("ffmpeg")
        func hashes(_ url: URL) async throws -> Data {
            try await ToolCommand.run(ffmpeg, ["-v", "error", "-i", url.path, "-map", "0:v:0", "-map", "0:a:0",
                "-c", "copy", "-f", "streamhash", "-hash", "sha256", "pipe:1"])
        }
        for (name, tag) in [("legacy", "XVID"), ("DX50", "DX50"), ("DIVX", "DIVX")] {
            let source = directory.appendingPathComponent(name + ".avi")
            let info = try await MediaTools.probe(source)
            guard info.videoTag == tag, info.prefersS92CMP4(), info.supportsSamsungCompatibilityCopy else {
                throw Failed(reason: "MPEG-4 Part 2 fixture was not recognized: " + tag)
            }
            let original = try await MediaTools.prepare(source, info: info)
            guard original.url == source, !original.isRemuxed else { throw Failed(reason: "Explicit original was changed") }
            let before = try await hashes(source)
            let remux = try await MediaTools.prepare(source, info: info, remux: true)
            defer { remux.cleanup() }
            guard remux.mediaInfo.container == "MP4", try await hashes(remux.url) == before else {
                throw Failed(reason: "Video or audio changed while repackaging " + tag)
            }
            if tag != "XVID" {
                let compatible = try await MediaTools.samsungCompatibilityCopy(source, info: info, audioIndex: nil,
                    externalSubtitle: nil, progress: { _ in })
                defer { compatible.cleanup() }
                guard compatible.mediaInfo.videoCodec == "h264", compatible.mediaInfo.audioTracks.map(\.codec) == ["aac"],
                      try await hashes(source) == before else { throw Failed(reason: "Invalid fallback for " + tag) }
            }
        }
        print("PASS XVID, DX50 and DIVX original, lossless MP4 video and audio SHA-256, H.264/AAC fallback")
    }

    static func checkCaptionPreservingAudioSelection(_ directory: URL) async throws {
        let ffmpeg = try MediaTools.executable("ffmpeg")
        let ffprobe = try MediaTools.executable("ffprobe")
        func signature(_ url: URL, _ kind: String) async throws -> Data {
            try await ToolCommand.run(ffprobe, ["-v", "error", "-select_streams", kind, "-show_data_hash", "sha256",
                "-show_entries", "stream=codec_name,extradata_hash:stream_disposition=default,forced:stream_tags=language,filename,mimetype",
                "-of", "compact=p=0", url.path])
        }
        func packets(_ url: URL, _ selector: String) async throws -> Data {
            try await ToolCommand.run(ffmpeg, ["-v", "error", "-i", url.path, "-map", selector,
                "-c", "copy", "-f", "streamhash", "-hash", "sha256", "pipe:1"])
        }
        for name in ["multi", "styled"] {
            let source = directory.appendingPathComponent(name + ".mkv")
            let info = try await MediaTools.probe(source)
            guard let selected = info.audioTracks.last else { throw Failed(reason: "Missing alternate audio") }
            let subtitles = try await signature(source, "s")
            let contents = try await packets(source, "0:s")
            let audio = try await packets(source, "0:\(selected.index)")
            let fonts = try await signature(source, "t")
            if name == "styled" {
                let descriptor = String(decoding: subtitles, as: UTF8.self)
                guard descriptor.contains("hdmv_pgs_subtitle"), descriptor.contains("ass"), descriptor.contains("forced=1"),
                      String(decoding: fonts, as: UTF8.self).contains("SHA256:") else { throw Failed(reason: "Incomplete subtitle fixture") }
                let movie = try await MediaTools.samsungCompatibilityCopy(source, info: info, audioIndex: selected.index,
                    externalSubtitle: nil, includeSubtitles: true, progress: { _ in })
                defer { movie.cleanup() }
                guard movie.mediaInfo.container == "MKV", movie.mediaInfo.videoCodec == "h264", movie.subtitleNotice == nil,
                      try await signature(movie.url, "s") == subtitles, try await packets(movie.url, "0:s") == contents,
                      try await signature(movie.url, "t") == fonts else {
                    throw Failed(reason: "Encoding a Samsung copy lost automatic captions, flags or embedded fonts")
                }
            }
            for alternate in (name == "styled" ? [false, true] : [false]) {
                let movie = try await MediaTools.prepare(source, info: info, audioIndex: selected.index,
                    remux: alternate, includeSubtitles: true)
                defer { movie.cleanup() }
                guard movie.mediaInfo.container == "MKV", movie.subtitleNotice == nil, movie.mediaInfo.audioTracks.count == 1,
                      try await signature(movie.url, "s") == subtitles, try await packets(movie.url, "0:s") == contents,
                      try await signature(movie.url, "t") == fonts, try await packets(movie.url, "0:a:0") == audio else {
                    throw Failed(reason: "Changing audio lost captions, fonts, flags or selected audio for " + name)
                }
            }
        }
        print("PASS audio selection retains SubRip, ASS styles, font SHA-256, PGS packets, languages and default/forced flags")
    }

    static func testSeek(_ directory: URL) async throws {
        // A refused preflight must happen before a media worker starts.
        do {
            try await MediaTools.encodeMovie(directory.appendingPathComponent("unlaunchable-tool"), arguments: [],
                                             output: directory.appendingPathComponent("oversize.mp4"), indexReservation: nil,
                                             estimatedOutputBytes: .max, duration: 100)
            throw Failed(reason: "Accepted an oversized seek window")
        } catch let error as MediaFailure {
            guard error.localizedDescription.contains("мест") else { throw error }
        }
        let url = directory.appendingPathComponent("seek.mp4")
        let info = try await MediaTools.probe(url)
        let full = try await MediaTools.prepare(url, info: info)
        for target in [44.3, 12.7, 83.9, 2.7, 0] {
            let result = try await MediaTools.slice(full, at: target, duration: info.duration)
            defer { result.media.cleanup() }
            // This fixture has a closed GOP every five seconds. B-frame/audio
            // preroll can shift the new player's clock by ~0.2s before its first picture.
            let expectedGOP = floor(target / 5) * 5
            guard abs(result.start - expectedGOP) < 0.35,
                  (result.media.url == full.url) == (expectedGOP == 0),
                  abs(result.media.duration + result.start - info.duration) < 0.35,
                  result.media.mediaInfo.audioTracks.map(\.language) == ["pol", "eng"] else {
                throw Failed(reason: "Invalid seek origin, duration or audio routing for target \(target)")
            }
            result.media.cleanup()
            guard FileManager.default.fileExists(atPath: full.url.path) else { throw Failed(reason: "Removed master during seek") }
        }
        print("PASS 90s indexed forward/backward/zero seek, time origin, two audio tracks and file lifecycle")
        try await checkPrecedingKeyframe(in: directory.appendingPathComponent("seek.ts"), targets: [44.3, 12.7, 83.9, 1.0])
        for ext in ["mpg", "vob", "ivf", "mxf"] {
            try await checkPrecedingKeyframe(in: directory.appendingPathComponent("seek." + ext), targets: [6.7])
        }
        print("PASS MPEG-TS, MPEG-PS/VOB, IVF and MXF seeks start with the preceding source keyframe and preserve the clock")
    }

    private static func checkPrecedingKeyframe(in source: URL, targets: [Double]) async throws {
        let info = try await MediaTools.probe(source)
        let full = try await MediaTools.prepare(source, info: info)
        defer { full.cleanup() }
        if source.pathExtension == "ts", info.timelineStart <= 100 || info.audioTracks.map(\.language) != ["pol", "eng"] {
            throw Failed(reason: "Missing TS timestamp offset or test audio tracks")
        }
        if info.container == "MPEG" {
            let remux = try await MediaTools.prepare(source, info: info, remux: true)
            defer { remux.cleanup() }
            func digest(_ url: URL) async throws -> Data {
                try await ToolCommand.run(MediaTools.executable("ffmpeg"), ["-v", "error", "-i", url.path,
                    "-map", "0:v:0", "-map", "0:a:0", "-c", "copy", "-f", "streamhash", "-hash", "sha256", "-"])
            }
            guard try await digest(source) == digest(remux.url), abs(remux.duration - info.duration) < 0.1 else {
                throw Failed(reason: "Full MPEG-PS remux lost video, audio or duration in " + source.lastPathComponent)
            }
        }

        let ffprobe = try MediaTools.executable("ffprobe")
        func packets(_ url: URL, interval: String) async throws -> [[String: Any]] {
            let args = ["-v", "error", "-fflags", "+genpts", "-select_streams", "v:0", "-read_intervals", interval,
                        "-show_packets", "-show_data_hash", "sha256", "-show_entries", "packet=pts_time,flags,data_hash",
                        "-of", "json", url.path]
            return try await MediaTools.json(ToolCommand.run(ffprobe, args))["packets"] as? [[String: Any]] ?? []
        }
        let keys = try await packets(source, interval: "%").compactMap { row -> (time: Double, hash: String)? in
            guard (row["flags"] as? String)?.contains("K") == true,
                  let string = row["pts_time"] as? String, let time = Double(string),
                  let hash = row["data_hash"] as? String else { return nil }
            return (time, hash)
        }
        for target in targets {
            let suffix = try await MediaTools.slice(full, at: target, duration: info.duration)
            defer { suffix.media.cleanup() }
            let first = try await packets(suffix.media.url, interval: "%+#1").first
            guard let key = keys.last(where: { $0.time <= info.timelineStart + target }),
                  first?["data_hash"] as? String == key.hash,
                  let raw = first?["pts_time"] as? String, let firstTime = Double(raw),
                  suffix.start <= target, suffix.media.mediaInfo.audioTracks.map(\.language) == info.audioTracks.map(\.language) else {
                throw Failed(reason: "\(source.lastPathComponent) did not start with the preceding source keyframe at \(target)")
            }
            let mapped = suffix.start + firstTime - suffix.media.mediaInfo.timelineStart
            guard abs(mapped - (key.time - info.timelineStart)) < 0.002,
                  abs(suffix.start + suffix.media.duration - info.duration) < 0.35 else {
                throw Failed(reason: "Wrong absolute playback clock in \(source.lastPathComponent) suffix at \(target)")
            }
            if info.container == "MPEG" {
                // Cutting in the middle of a PES can leave an undecodable first audio packet.
                _ = try await ToolCommand.run(MediaTools.executable("ffmpeg"), ["-v", "error", "-xerror", "-i", suffix.media.url.path,
                    "-map", "0:V:0", "-map", "0:a:0", "-f", "null", "-"])
            }
        }
    }

    static func checkPartialMKV(_ directory: URL) async throws {
        let url = directory.appendingPathComponent("downloading.mkv")
        let movie = try Data(contentsOf: directory.appendingPathComponent("multi.mkv"))
        // A downloader can write the end first, so the file already reports its final size.
        try Data().write(to: url)
        let writer = try FileHandle(forWritingTo: url)
        defer { try? writer.close() }
        try writer.seek(toOffset: UInt64(movie.count - 4096))
        try writer.write(contentsOf: movie.suffix(4096))
        do {
            _ = try await MediaTools.probe(url)
            throw Failed(reason: "Accepted an MKV with a missing header")
        } catch let error as MediaFailure {
            guard error.localizedDescription.contains("Докачайте файл") else {
                throw Failed(reason: "Missing download guidance: \(error.localizedDescription)")
            }
        }
        try writer.seek(toOffset: 0)
        try writer.write(contentsOf: movie.dropLast(4096))
        let info = try await MediaTools.probe(url)
        guard info.container == "MKV", info.duration > 0, info.audioTracks.count == 2 else {
            throw Failed(reason: "Completed MKV stayed unreadable")
        }
        print("PASS missing MKV header diagnosis and playback metadata after completing the same file")
    }

    static func checkProbeAndAudio(_ directory: URL) async throws {
        let pending = directory.appendingPathComponent("downloading.avi")
        try Data().write(to: pending)
        do {
            _ = try await MediaTools.probe(pending)
            throw Failed(reason: "Empty video accepted")
        } catch let error as MediaFailure {
            guard error.localizedDescription.contains("0 байт") else { throw Failed(reason: "Missing empty-file diagnosis") }
        }
        try Data(contentsOf: directory.appendingPathComponent("legacy.avi")).write(to: pending)
        let downloaded = try await MediaTools.probe(pending)
        guard downloaded.container == "AVI" && downloaded.duration > 0 else { throw Failed(reason: "Completed download stayed unreadable") }
        print("PASS empty file diagnosis and reading the same file after download")
        let file = directory.appendingPathComponent("dts.mkv")
        let previewDuration = try await MediaTools.listDuration(file)
        let info = try await MediaTools.probe(file)
        guard previewDuration == info.duration, info.videoProfile != nil, info.videoLevel != nil, info.bitDepth == 8,
              let dub = info.effectiveAudio(nil), dub.codec == "dts", dub.language == "rus",
              let commentary = info.audioTracks.first(where: { $0.codec == "ac3" && $0.language == "eng" }),
              info.samsungCompatibilityIssue() == nil, info.samsungAudioConversionIndex(audioIndex: nil) == dub.index,
              info.samsungCompatibilityIssue(audioIndex: commentary.index) == nil,
              info.samsungAudioConversionIndex(audioIndex: commentary.index) == nil else {
            throw Failed(reason: "An English AC-3 commentary blocked the default Russian DTS soundtrack")
        }
        let ffprobe = try MediaTools.executable("ffprobe")
        let artwork = try await ToolCommand.run(ffprobe, ["-v", "error", "-select_streams", "v:1",
            "-show_entries", "stream=codec_name:stream_disposition=attached_pic", "-of", "csv=p=0", file.path])
        guard String(decoding: artwork, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "mjpeg,1",
              info.videoStreamCount == 1 else {
            throw Failed(reason: "Expected a Matroska episode with a separate JPEG cover")
        }
        let direct = try await MediaTools.prepare(file, info: info, includeSubtitles: true)
        defer { direct.cleanup() }
        guard direct.url == file, !direct.isRemuxed else { throw Failed(reason: "Expected the original MKV for direct seek") }
        let seek = try await MediaTools.slice(direct, at: 0.2, duration: info.duration)
        defer { seek.media.cleanup() }
        guard seek.media.url != file, seek.media.mediaInfo.videoStreamCount == 1,
              seek.media.mediaInfo.audioTracks.map(\.language) == ["rus", "eng"],
              seek.media.mediaInfo.subtitleTracks.map(\.codec) == ["subrip"] else {
            throw Failed(reason: "Direct Matroska seek promoted the JPEG cover or lost audio or subtitles")
        }
        print("PASS direct Matroska seek with JPEG cover, both audio tracks and embedded subtitles")
        let movie = try await MediaTools.prepare(file, info: info, audioIndex: dub.index, convertAudioForSamsung: true)
        defer { movie.cleanup() }
        let ffmpeg = try MediaTools.executable("ffmpeg")
        let videoHash = ["-map", "0:V:0", "-c", "copy", "-f", "hash", "-hash", "sha256", "pipe:1"]
        let sourceHash = try await ToolCommand.run(ffmpeg, ["-v", "error", "-i", file.path] + videoHash)
        let resultHash = try await ToolCommand.run(ffmpeg, ["-v", "error", "-i", movie.url.path] + videoHash)
        guard movie.mediaInfo.videoStreamCount == 1, sourceHash == resultHash else {
            throw Failed(reason: "Preparing the DTS dub changed the episode's video or promoted its cover to a video track")
        }
        guard movie.mediaInfo.audioTracks.count == 1, let converted = movie.mediaInfo.audioTracks.first,
              converted.codec == "ac3", converted.language == "rus", converted.title == dub.title,
              converted.channels == 6, converted.isDefault, movie.mediaInfo.subtitleTracks.isEmpty else {
            throw Failed(reason: "Automatic playback did not preserve the selected dub and subtitle setting")
        }
        let cacheURL = directory.appendingPathComponent("probe-cache")
        let cache = MediaProbeDiskCache(directory: cacheURL)
        await cache.storeDuration(previewDuration, revision: "original")
        let lightCache = MediaProbeDiskCache(directory: cacheURL)
        guard await lightCache.readDuration("original") == previewDuration, await lightCache.readProbe("original") == nil else {
            throw Failed(reason: "Duration-only cache failed to reopen independently from full metadata")
        }
        let header = Data("header".utf8)
        await cache.storeDuration(previewDuration, revision: "original", header: header)
        guard case .header(let bytes) = await lightCache.readProbe("original"), bytes == header else {
            throw Failed(reason: "Could not upgrade an older duration entry")
        }
        await cache.store(info, revision: "original")
        await cache.storeDuration(999, revision: "original", header: header)
        let reopened = MediaProbeDiskCache(directory: cacheURL)
        guard case .full(let same) = await reopened.readProbe("original"), same == info,
              await reopened.readDuration("original") == info.duration,
              await reopened.readProbe("changed") == nil, await reopened.readDuration("changed") == nil else {
            throw Failed(reason: "Persistent probe revision mismatch")
        }
        let disk = MediaProbeDiskCache(directory: directory.appendingPathComponent("LumaCast/MediaInfo-v1"))
        let copy = directory.appendingPathComponent("header-copy.mkv")
        try FileManager.default.copyItem(at: file, to: copy)
        let revision = try MediaTools.fileRevision(copy)
        let tracks = try await MediaTools.readTrackLists(copy)
        guard case .header(let raw) = await disk.readProbe(revision),
              tracks.audio == info.audioTracks, tracks.subtitles == info.subtitleTracks,
              await disk.readDuration(revision) == previewDuration else {
            throw Failed(reason: "Track scan failed to persist the verified header and duration")
        }
        // A copy with its own inode starts outside the in-memory caches. A
        // distinctive title makes a redundant probe observable in both paths.
        let fresh = directory.appendingPathComponent("header-reuse.mkv")
        try FileManager.default.copyItem(at: file, to: fresh)
        let freshRevision = try MediaTools.fileRevision(fresh)
        let marked = String(decoding: raw, as: UTF8.self).replacingOccurrences(of: "LostFilm", with: "Cached dub")
        await disk.storeDuration(previewDuration, revision: freshRevision, header: Data(marked.utf8))
        let cachedTracks = try await MediaTools.readTrackLists(fresh)
        let upgraded = try await MediaTools.probe(fresh)
        guard cachedTracks.audio.first?.title == "Cached dub", upgraded.audioTracks == cachedTracks.audio,
              upgraded.subtitleTracks == info.subtitleTracks, upgraded.duration == info.duration,
              case .full(let stored) = await disk.readProbe(freshRevision), stored == upgraded else {
            throw Failed(reason: "The track list or full metadata did not reuse the disk header")
        }
        let damaged = directory.appendingPathComponent("invalid-header.mkv")
        try FileManager.default.copyItem(at: file, to: damaged)
        await disk.storeDuration(0, revision: try MediaTools.fileRevision(damaged), header: Data("{}".utf8))
        guard try await MediaTools.probe(damaged) == info else { throw Failed(reason: "Bad cached header prevented a fresh probe") }
        print("PASS track scans cache headers, full probes upgrade them and damaged headers fall back to ffprobe")
        let headers = RecentProbeHeaders()
        let maximumHeader = Data(repeating: 0, count: 64 * 1024)
        await cache.storeDuration(12, revision: "too-large", header: maximumHeader)
        guard await cache.readDuration("too-large") == 12, await cache.readProbe("too-large") == nil else {
            throw Failed(reason: "Oversized disk header did not fall back to a duration-only entry")
        }
        for number in 0...32 { await headers.store(maximumHeader, revision: String(number)) }
        await headers.store(maximumHeader + Data([1]), revision: "oversize")
        guard await headers.read("0") == nil, await headers.read("1") == maximumHeader,
              await headers.read("32") == maximumHeader, await headers.read("oversize") == nil else {
            throw Failed(reason: "Raw header cache exceeded its size or count limit")
        }
        let fm = FileManager.default
        let otherFolder = cacheURL.appendingPathComponent(String(repeating: "f", count: 64) + ".plist")
        let otherFile = cacheURL.appendingPathComponent("notes.plist")
        try fm.createDirectory(at: otherFolder, withIntermediateDirectories: false)
        try Data([1]).write(to: otherFolder.appendingPathComponent("keep"))
        try Data([2]).write(to: otherFile)
        for index in 0..<256 {
            let digits = String(index, radix: 16)
            let filename = String(repeating: "0", count: 64 - digits.count) + digits + ".plist"
            try Data().write(to: cacheURL.appendingPathComponent(filename))
        }
        for url in [otherFolder, otherFile] {
            try fm.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: url.path)
        }
        await reopened.store(info, revision: "recent")
        guard try fm.contentsOfDirectory(atPath: cacheURL.path).count == 258,
              try Data(contentsOf: otherFolder.appendingPathComponent("keep")) == Data([1]),
              try Data(contentsOf: otherFile) == Data([2]) else {
            throw Failed(reason: "Probe cache trimming removed unrelated data or kept too many records")
        }
        // Replace a movie in place after it was cached. The new path must be probed afresh.
        try Data(contentsOf: directory.appendingPathComponent("legacy.avi")).write(to: file, options: .atomic)
        let newDuration = try await MediaTools.listDuration(file)
        let updated = try await MediaTools.probe(file)
        guard newDuration != previewDuration, newDuration == updated.duration,
              updated.container == "AVI", updated.audioTracks.count == 1 else { throw Failed(reason: "Stale probe after replacing a file") }
        print("PASS list duration survives reopening, is superseded by full metadata, and follows file changes")
        print("PASS default Russian DTS dub converted to AC-3 5.1, optional English commentary and JPEG cover, unchanged video and probe cache invalidation")
    }

    static func checkSamsungAudioConversion(_ directory: URL) async throws {
        for (name, codec, channels) in [("dts-only", "ac3", 6), ("truehd-only", "aac", 2)] {
            let source = directory.appendingPathComponent(name + ".mkv")
            let info = try await MediaTools.probe(source)
            guard let index = info.samsungAudioConversionIndex(audioIndex: nil), info.samsungCompatibilityIssue() == nil,
                  !info.subtitleTracks.isEmpty else { throw Failed(reason: "Missing Samsung audio conversion for " + name) }
            let keepCaptions = name == "truehd-only"
            let result = try await MediaTools.prepare(source, info: info, audioIndex: index,
                                                      includeSubtitles: keepCaptions, convertAudioForSamsung: true)
            defer { result.cleanup() }
            let out = result.mediaInfo
            guard out.audioTracks.count == 1, let track = out.audioTracks.first, track.codec == codec,
                  track.channels == channels, track.language == info.audioTracks[0].language, track.isDefault,
                  abs(out.duration - info.duration) < 0.25, out.subtitleTracks.isEmpty != keepCaptions,
                  out.dolbyConfiguration == info.dolbyConfiguration, out.dynamicHDR10Plus == info.dynamicHDR10Plus else {
                throw Failed(reason: "Incorrect Samsung soundtrack for " + name)
            }
            try FileManager.default.copyItem(at: result.url, to: directory.appendingPathComponent(name + "-converted.mkv"))
        }
        print("PASS Samsung DTS 5.1 to AC-3 and TrueHD stereo to AAC, language, subtitle choice and duration")
    }

    static func requireSubtitleEncoding(_ bytes: Data?) throws -> Data {
        guard let bytes else { throw Failed(reason: "Could not create subtitle fixture") }
        return bytes
    }

    static func testExternalSRT(_ directory: URL) async throws {
        let shortSRT = directory.appendingPathComponent("Русские субтитры.srt")
        try Data("1\n00:00:00,100 --> 00:00:00,600\nПривет!\n".utf8).write(to: shortSRT)
        for name in ["multi.mkv", "seek.mp4"] {
            if name == "seek.mp4" {
                try Data("1\n00:01:00,000 --> 00:01:02,000\nПривет!\n".utf8).write(to: shortSRT)
            }
            let source = directory.appendingPathComponent(name)
            let info = try await MediaTools.probe(source)
            let movie = try await MediaTools.prepare(source, info: info, externalSubtitle: shortSRT, includeSubtitles: true)
            defer { movie.cleanup() }
            let out = movie.mediaInfo
            guard movie.isRemuxed, out.videoCodec == info.videoCodec, out.audioTracks.map(\.language) == info.audioTracks.map(\.language),
                  out.subtitleTracks.count == info.subtitleTracks.count + 1, out.subtitleTracks[0].isDefault,
                  out.subtitleTracks[0].codec == (name.hasSuffix(".mkv") ? "subrip" : "mov_text") else {
                throw Failed(reason: "External SRT missing or media tracks changed in " + name)
            }
            let rendered = try await ToolCommand.run(MediaTools.executable("ffmpeg"), ["-v", "error", "-i", movie.url.path,
                "-map", "0:s:0", "-f", "srt", "pipe:1"])
            guard String(decoding: rendered, as: UTF8.self).contains("Привет!") else { throw Failed(reason: "SRT text lost") }
            if name == "seek.mp4" {
                let window = try await MediaTools.slice(movie, at: 44.3, duration: info.duration)
                defer { window.media.cleanup() }
                let data = try await ToolCommand.run(MediaTools.executable("ffprobe"), ["-v", "error", "-select_streams", "s:0",
                    "-show_packets", "-show_entries", "packet=pts_time,size", "-of", "json", window.media.url.path])
                let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                let packets = json?["packets"] as? [[String: Any]] ?? []
                // mov_text includes two-byte empty cues between displayed captions.
                guard let cue = packets.first(where: { Int($0["size"] as? String ?? "") ?? 0 > 2 }),
                      let stamp = Double(cue["pts_time"] as? String ?? ""), abs(window.start + stamp - 60) < 0.4 else {
                    throw Failed(reason: "External SRT lost sync in server seek window at \(window.start) with packets \(packets)")
                }
            }
        }
        let arrowText = "01:39 --> 02:45"
        let captions = "1\r\n00:00:00,100 --> 00:00:00,400\r\n\(arrowText)\r\nIntro\r\n\r\n2\r\n00:00:00,500 --> 00:00:00,900\r\nПривет, мир!\r\n\r\n3\r\n00:00:01,300 --> 00:00:01,500\r\nEnd\r\n"
        let utf8 = Data(captions.utf8)
        let encodings = [
            try requireSubtitleEncoding(captions.data(using: .windowsCP1251)),
            Data([0xEF, 0xBB, 0xBF]) + utf8,
            Data([0xFF, 0xFE]) + (try requireSubtitleEncoding(captions.data(using: .utf16LittleEndian))),
            Data([0xFE, 0xFF]) + (try requireSubtitleEncoding(captions.data(using: .utf16BigEndian))),
            try requireSubtitleEncoding(captions.data(using: .utf16LittleEndian))
        ]
        let source = directory.appendingPathComponent("multi.mkv")
        let info = try await MediaTools.probe(source)
        for bytes in encodings {
            try bytes.write(to: shortSRT)
            let movie = try await MediaTools.prepare(source, info: info, externalSubtitle: shortSRT, includeSubtitles: true)
            defer { movie.cleanup() }
            let rendered = try await ToolCommand.run(MediaTools.executable("ffmpeg"), ["-v", "error", "-i", movie.url.path,
                "-map", "0:s:0", "-f", "srt", "pipe:1"])
            let text = String(decoding: rendered, as: UTF8.self)
            guard [arrowText, "Intro", "Привет, мир!", "End"].allSatisfy(text.contains),
                  movie.mediaInfo.subtitleTracks.first?.title == "Русские субтитры",
                  try Data(contentsOf: shortSRT) == bytes else { throw Failed(reason: "SRT cue, track title or original bytes changed") }
        }
        for damaged in [utf8 + Data("\r\n4\r\nbad timing\r\nSkipped cue".utf8),
                        utf8 + Data("\r\n4\r\n00:00:01,500 --> 00:00:01,000\r\nBackwards".utf8),
                        Data([0xEF, 0xBB, 0xBF]) + utf8 + Data([0xff]),
                        utf8 + Data([0, 1, 2])] {
            try damaged.write(to: shortSRT)
            do {
                try await MediaTools.validateExternalSubtitle(shortSRT)
                throw Failed(reason: "Choosing an SRT with a damaged final cue or encoding succeeded")
            } catch is MediaFailure {}
        }
        try Data("invalid subtitle".utf8).write(to: shortSRT)
        var rejected = false
        do { _ = try await ExternalSRT(shortSRT) } catch { rejected = true }
        guard rejected else { throw Failed(reason: "Invalid external SRT accepted") }
        print("PASS external UTF-8/UTF-16/Windows-1251 SRT in MKV/MP4, literal arrow in cue text, damaged sidecars rejected")
    }

    static func testDisabledSubtitles(_ directory: URL) async throws {
        let files = FileManager.default
        let attachment = directory.appendingPathComponent("text.srt")
        let missing = directory.appendingPathComponent("removed.srt")
        let ffprobe = try MediaTools.executable("ffprobe")
        func subtitleFlags(_ url: URL) async throws -> [[String: Int]] {
            let data = try await ToolCommand.run(ffprobe, ["-v", "error", "-select_streams", "s", "-show_entries",
                "stream_disposition=default,forced", "-of", "json", url.path])
            let streams = try MediaTools.json(data)["streams"] as? [[String: Any]] ?? []
            return streams.compactMap { $0["disposition"] as? [String: Int] }
        }

        for name in ["captioned", "captioned-hdr"] {
            let source = directory.appendingPathComponent(name + ".mkv")
            let info = try await MediaTools.probe(source)
            let flags = try await subtitleFlags(source)
            guard flags.contains(where: { $0["forced"] == 1 }) && info.audioTracks.count == 2 else {
                throw Failed(reason: "Expected a forced subtitle and two audio tracks")
            }
            if name == "captioned" {
                guard flags.map({ $0["default"] }) == [1, 0], flags.map({ $0["forced"] }) == [0, 1],
                      info.audioTracks.map(\.isDefault) == [false, true] else {
                    throw Failed(reason: "Missing independent defaults in subtitle fixture")
                }
            } else if !info.dynamicHDR10Plus || !info.dolbyVision {
                throw Failed(reason: "Missing hybrid Dolby Vision / HDR10+ fixture")
            }
            // Callers that omit the preference must filter even forced tracks
            // and skip attached files, including on the dynamic HDR path.
            let off = try await MediaTools.prepare(source, info: info, externalSubtitle: attachment)
            defer { off.cleanup() }
            let output = off.mediaInfo
            guard off.url != source, off.isRemuxed, off.subtitleNotice == nil,
                  try await subtitleFlags(off.url).isEmpty, output.subtitleTracks.isEmpty,
                  output.audioTracks.map(\.codec) == info.audioTracks.map(\.codec),
                  output.audioTracks.map(\.language) == info.audioTracks.map(\.language),
                  output.audioTracks.map(\.isDefault) == info.audioTracks.map(\.isDefault),
                  output.hdrMetadata == info.hdrMetadata, output.dolbyConfiguration == info.dolbyConfiguration,
                  output.dynamicHDR10Plus == info.dynamicHDR10Plus else {
                throw Failed(reason: "Subtitle-only filtering changed audio, HDR or left a caption: " + name)
            }
            try files.copyItem(at: off.url, to: directory.appendingPathComponent(name + "-off.media"))
            if name == "captioned" {
                let seek = try await MediaTools.slice(off, at: 44.3, duration: info.duration)
                defer { seek.media.cleanup() }
                guard try await subtitleFlags(seek.media.url).isEmpty, seek.start <= 44.3,
                      seek.media.mediaInfo.audioTracks.map(\.isDefault) == [false, true] else {
                    throw Failed(reason: "Server-side seek reintroduced tracks or changed the default audio")
                }
                let on = try await MediaTools.prepare(source, info: info, externalSubtitle: attachment, includeSubtitles: true)
                defer { on.cleanup() }
                let restored = try await subtitleFlags(on.url)
                guard restored.count == 3, restored[0]["default"] == 1, restored[2]["forced"] == 1 else {
                    throw Failed(reason: "Re-enabling lost the attached, embedded or forced caption")
                }
            }
        }

        let clean = directory.appendingPathComponent("seek.mp4")
        let info = try await MediaTools.probe(clean)
        let direct = try await MediaTools.prepare(clean, info: info, externalSubtitle: missing, includeSubtitles: false)
        defer { direct.cleanup() }
        guard direct.url == clean, !direct.isRemuxed, direct.subtitleNotice == nil else {
            throw Failed(reason: "A source without captions should pass through directly with subtitles off")
        }
        print("PASS default/forced/attached subtitles off and on, missing SRT, automatic audio order, seek and dynamic HDR")
    }

    static func testSubtitleSelection(_ directory: URL) async throws {
        let ffmpeg = try MediaTools.executable("ffmpeg")
        let ffprobe = try MediaTools.executable("ffprobe")
        let missingSRT = directory.appendingPathComponent("missing.srt")
        func text(_ file: URL, stream: String) async throws -> String {
            let data = try await ToolCommand.run(ffmpeg, ["-v", "error", "-i", file.path, "-map", stream, "-c:s", "srt", "-f", "srt", "pipe:1"])
            return String(decoding: data, as: UTF8.self)
        }
        for name in ["captioned.mkv", "gab2-subtitles.avi"] {
            let source = directory.appendingPathComponent(name)
            let info = try await MediaTools.probe(source)
            guard info.subtitleTracks.count == 2, let selected = info.subtitleTracks.last else {
                throw Failed(reason: "Missing embedded captions in " + name)
            }
            func prepare(_ index: Int) async throws -> PreparedMedia {
                if info.isLegacyMPEG4AVI {
                    return try await MediaTools.samsungCompatibilityCopy(source, info: info, audioIndex: nil, externalSubtitle: missingSRT,
                        includeSubtitles: true, subtitleIndex: index, progress: { _ in })
                }
                return try await MediaTools.prepare(source, info: info, externalSubtitle: missingSRT, includeSubtitles: true, subtitleIndex: index)
            }
            let media = try await prepare(selected.index)
            defer { media.cleanup() }
            let wanted = try await text(source, stream: "0:\(selected.index)")
            let actual = try await text(media.url, stream: "0:s:0")
            guard media.mediaInfo.subtitleTracks.count == 1, let track = media.mediaInfo.subtitleTracks.first,
                  track.language == selected.language, track.isDefault, actual.contains("English"),
                  wanted.contains("English"), media.subtitleNotice == nil else { throw Failed(reason: "Wrong subtitle selection for " + name) }
            if !info.isLegacyMPEG4AVI {
                guard actual == wanted, media.mediaInfo.videoCodec == info.videoCodec,
                      media.mediaInfo.audioTracks.map(\.codec) == info.audioTracks.map(\.codec) else {
                    throw Failed(reason: "Changed video, audio or selected subtitle contents")
                }
                let reuse = try await MediaTools.prepare(media.url, info: media.mediaInfo, includeSubtitles: true, subtitleIndex: track.index)
                guard reuse.url == media.url, reuse.scratchDirectory == nil else { throw Failed(reason: "Single default subtitle repackaged unnecessarily") }
                let window = try await MediaTools.slice(media, at: 44.3, duration: info.duration)
                defer { window.media.cleanup() }
                guard window.media.mediaInfo.subtitleTracks.count == 1, window.media.mediaInfo.subtitleTracks.first?.isDefault == true,
                      try await text(window.media.url, stream: "0:s:0").contains("Selected after seek") else {
                    throw Failed(reason: "Seek lost selected captions")
                }
            }
            do {
                let unexpected = try await prepare(999)
                unexpected.cleanup()
                throw Failed(reason: "A nonexistent embedded caption was accepted")
            } catch let failure as MediaFailure {
                guard failure.localizedDescription.contains("Дорожка субтитров") else { throw failure }
            }
        }

        let styled = directory.appendingPathComponent("styled.mkv")
        let info = try await MediaTools.probe(styled)
        func packets(_ url: URL, _ stream: String) async throws -> Data {
            try await ToolCommand.run(ffprobe, ["-v", "error", "-select_streams", stream, "-show_packets", "-show_data_hash", "sha256",
                "-show_entries", "packet=data_hash", "-of", "csv=p=0", url.path])
        }
        for selection in info.subtitleTracks {
            let media = try await MediaTools.prepare(styled, info: info, includeSubtitles: true, subtitleIndex: selection.index)
            defer { media.cleanup() }
            let before = try await packets(styled, String(selection.index))
            guard !before.isEmpty, media.mediaInfo.subtitleTracks.count == 1, media.mediaInfo.subtitleTracks.first?.codec == selection.codec,
                  media.mediaInfo.subtitleTracks.first?.isDefault == true, try await packets(media.url, "s:0") == before else {
                throw Failed(reason: "Changed selected styled/bitmap subtitle packets")
            }
        }
        print("PASS select exact embedded subtitle and language, default flag, bitmap and styled packet hashes, seek and Samsung H.264 fallback")
    }

    static func testMatroskaCaptionSeek(_ directory: URL) async throws {
        let source = directory.appendingPathComponent("overlap.mkv")
        let info = try await MediaTools.probe(source)
        guard info.subtitleTracks.map(\.language) == ["en", "en-US", "eng"] else {
            throw Failed(reason: "Missing original ISO and BCP 47 language tags")
        }
        for track in info.subtitleTracks.prefix(2) {
            let mp4 = try await MediaTools.prepare(source, info: info, remux: true, includeSubtitles: true, subtitleIndex: track.index)
            defer { mp4.cleanup() }
            guard mp4.mediaInfo.container == "MP4", mp4.mediaInfo.subtitleTracks.map(\.language) == ["eng"],
                  mp4.mediaInfo.subtitleTracks.map(\.codec) == ["mov_text"], mp4.mediaInfo.subtitleTracks.first?.isDefault == true else {
                throw Failed(reason: "Wrong MP4 remux of subtitle tagged \(track.language)")
            }
        }
        print("PASS MP4 subtitles tagged en and en-US retain their language as eng")

        let full = try await MediaTools.prepare(source, info: info, includeSubtitles: true)
        defer { full.cleanup() }
        let window = try await MediaTools.slice(full, at: 12, duration: info.duration)
        defer { window.media.cleanup() }
        let windowInfo = window.media.mediaInfo
        guard windowInfo.subtitleTracks.map(\.language) == info.subtitleTracks.map(\.language),
              windowInfo.subtitleTracks.map(\.codec) == ["subrip", "subrip", "ass"],
              windowInfo.subtitleTracks.map(\.title) == info.subtitleTracks.map(\.title),
              windowInfo.subtitleTracks.map(\.subtitleRoles) == info.subtitleTracks.map(\.subtitleRoles),
              windowInfo.subtitleTracks.map(\.isDefault) == info.subtitleTracks.map(\.isDefault) else {
            throw Failed(reason: "Changed subtitle metadata during a Matroska seek")
        }
        let ffprobe = try MediaTools.executable("ffprobe")
        func packets(_ url: URL, select: String) async throws -> [[String: Any]] {
            let bytes = try await ToolCommand.run(ffprobe, ["-v", "error", "-select_streams", select, "-show_packets",
                "-show_data_hash", "sha256", "-show_entries", "packet=pts_time,duration_time,data_hash", "-of", "json", url.path])
            return try MediaTools.json(bytes)["packets"] as? [[String: Any]] ?? []
        }
        for index in info.subtitleTracks.indices {
            let original = try await packets(source, select: "s:\(index)")
            let cut = try await packets(window.media.url, select: "s:\(index)")
            let offset = window.start - windowInfo.timelineStart
            guard original.count == 3, cut.count == 2,
                  cut.compactMap({ $0["data_hash"] as? String }) == original.dropFirst().compactMap({ $0["data_hash"] as? String }),
                  let overlap = Double(cut[0]["pts_time"] as? String ?? ""),
                  let duration = Double(cut[0]["duration_time"] as? String ?? ""),
                  let later = Double(cut[1]["pts_time"] as? String ?? ""),
                  abs(offset + overlap - 10) < 0.1, abs(offset + overlap + duration - 15) < 0.1,
                  abs(offset + later - 18) < 0.1 else {
                throw Failed(reason: "Lost or misaligned captions during Matroska seek: \(cut)")
            }
        }
        let fontFields = ["-v", "error", "-select_streams", "t:0", "-show_data_hash", "sha256",
                          "-show_entries", "stream=extradata_hash:stream_tags=filename,mimetype", "-of", "json"]
        let font = try await ToolCommand.run(ffprobe, fontFields + [source.path])
        let copiedFont = try await ToolCommand.run(ffprobe, fontFields + [window.media.url.path])
        guard String(decoding: font, as: UTF8.self).contains("fixture.ttf"), font == copiedFont else {
            throw Failed(reason: "Matroska seek lost or changed the embedded font")
        }
        for stream in ["v:0", "a:0", "a:1"] {
            let original = try await packets(source, select: stream).compactMap { $0["data_hash"] as? String }
            let cut = try await packets(window.media.url, select: stream).compactMap { $0["data_hash"] as? String }
            guard !cut.isEmpty, Array(original.suffix(cut.count)) == cut else {
                throw Failed(reason: "Matroska seek changed or lost packets in \(stream)")
            }
        }
        print("PASS Matroska seek clips overlapping SubRip and ASS cues, keeps later timing and copies A/V and fonts")
    }

    static func testBitmapSubtitleSeek(_ directory: URL) async throws {
        let ffmpeg = try MediaTools.executable("ffmpeg")
        func renderedFrame(_ movie: URL, at time: Double) async throws -> Substring {
            let args = ["-v", "error", "-xerror", "-i", movie.path, "-filter_complex", "[0:v][0:s]overlay",
                        "-ss", String(time), "-frames:v", "1", "-f", "framemd5", "pipe:1"]
            let data = try await ToolCommand.run(ffmpeg, args)
            let frame = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first(where: { !$0.hasPrefix("#") })
            guard let digest = frame?.split(separator: ",").last?.split(whereSeparator: \.isWhitespace).first else {
                throw Failed(reason: "Missing rendered PGS test video frame")
            }
            return digest
        }
        let source = directory.appendingPathComponent("bitmap-dependent.mkv")
        let info = try await MediaTools.probe(source)
        let movie = try await MediaTools.prepare(source, info: info, includeSubtitles: true)
        defer { movie.cleanup() }
        let palette = try await renderedFrame(source, at: 5)
        let changedPalette = try await renderedFrame(source, at: 11)
        let cleared = try await renderedFrame(source, at: 17)
        guard Set([palette, changedPalette, cleared]).count == 3 else {
            throw Failed(reason: "PGS fixture did not render a dependent palette update and a clear set")
        }
        let active = try await MediaTools.slice(movie, at: 11, duration: info.duration)
        defer { active.media.cleanup() }
        let afterClear = try await MediaTools.slice(movie, at: 17, duration: info.duration)
        defer { afterClear.media.cleanup() }
        guard active.media.subtitleNotice == nil, afterClear.media.subtitleNotice == nil,
              try await renderedFrame(active.media.url, at: 0) == changedPalette,
              try await renderedFrame(active.media.url, at: 4.2) == cleared,
              try await renderedFrame(afterClear.media.url, at: 0) == cleared else {
            throw Failed(reason: "PGS seek lost the active bitmap or replayed a superseded bitmap")
        }
        let terminal = directory.appendingPathComponent("bitmap-terminal.mkv")
        let terminalInfo = try await MediaTools.probe(terminal)
        let stillImage = try await MediaTools.prepare(terminal, info: terminalInfo, includeSubtitles: true)
        defer { stillImage.cleanup() }
        let window = try await MediaTools.slice(stillImage, at: 17, duration: terminalInfo.duration)
        defer { window.media.cleanup() }
        guard window.media.subtitleNotice == nil,
              try await renderedFrame(window.media.url, at: 0) == palette,
              try await renderedFrame(window.media.url, at: 3) == palette,
              abs(window.media.duration - window.media.mediaInfo.timelineStart + window.start - terminalInfo.duration) < 0.1 else {
            throw Failed(reason: "PGS seek lost a final display set without an explicit clear or extended playback")
        }
        print("PASS Matroska PGS seek restores dependent palettes and objects from the first frame and keeps clear and terminal states")
    }

    static func testTimelineAndCodecCompatibility(_ directory: URL) async throws {
        let srt = directory.appendingPathComponent("long.srt")
        try Data("1\n00:00:00,100 --> 00:00:09,000\nFinal line\n\n2\n00:00:12,000 --> 00:00:13,000\nToo late\n".utf8).write(to: srt)
        let ffmpeg = try MediaTools.executable("ffmpeg")
        for name in ["multi.mkv", "dts-only.mkv", "surround.avi"] {
            let source = directory.appendingPathComponent(name)
            let info = try await MediaTools.probe(source)
            let result: PreparedMedia
            if name == "surround.avi" {
                result = try await MediaTools.samsungCompatibilityCopy(source, info: info, audioIndex: nil, externalSubtitle: srt,
                    includeSubtitles: true, progress: { _ in })
                guard result.mediaInfo.audioTracks.first?.codec == "aac", result.mediaInfo.audioTracks.first?.channels == 6 else {
                    throw Failed(reason: "Lost 5.1 audio in the Samsung fallback")
                }
            } else {
                let convert = name == "dts-only.mkv"
                result = try await MediaTools.prepare(source, info: info, audioIndex: convert ? info.audioTracks.first?.index : nil,
                    externalSubtitle: srt, includeSubtitles: true, convertAudioForSamsung: convert)
            }
            defer { result.cleanup() }
            let exported = try await ToolCommand.run(ffmpeg, ["-v", "error", "-i", result.url.path, "-map", "0:s:0", "-f", "srt", "pipe:1"])
            let text = String(decoding: exported, as: UTF8.self)
            guard abs(result.duration - info.duration) < 0.15, text.contains("Final line"), !text.contains("Too late"),
                  !text.contains("00:00:09,000"), result.mediaInfo.subtitleTracks.first?.isDefault == true else {
                throw Failed(reason: "An external cue survived past the end, disappeared, or stretched " + name)
            }
        }
        let movie = directory.appendingPathComponent("bt709.mp4")
        let short = try await MediaTools.probe(movie)
        try Data("1\n00:00:12,000 --> 00:00:13,000\nOutside\n".utf8).write(to: srt)
        let direct = try await MediaTools.prepare(movie, info: short, externalSubtitle: srt, includeSubtitles: true)
        defer { direct.cleanup() }
        guard direct.url == movie, direct.mediaInfo.subtitleTracks.isEmpty else { throw Failed(reason: "Empty sidecar created a temporary movie") }
        let defaultCaptions = directory.appendingPathComponent("multi.mkv")
        let withCaptions = try await MediaTools.probe(defaultCaptions)
        let withoutSubstitute = try await MediaTools.prepare(defaultCaptions, info: withCaptions, externalSubtitle: srt, includeSubtitles: true)
        defer { withoutSubstitute.cleanup() }
        guard withCaptions.subtitleTracks.contains(where: \.isDefault), withoutSubstitute.mediaInfo.subtitleTracks.isEmpty else {
            throw Failed(reason: "Embedded default track replaced the selected out-of-range SRT")
        }

        let quicktime = directory.appendingPathComponent("quicktime.mov")
        let sourceInfo = try await MediaTools.probe(quicktime)
        let filtered = try await MediaTools.prepare(quicktime, info: sourceInfo)
        defer { filtered.cleanup() }
        func hashes(_ url: URL) async throws -> Data {
            try await ToolCommand.run(ffmpeg, ["-v", "error", "-i", url.path, "-map", "0:v", "-map", "0:a", "-c", "copy",
                "-f", "streamhash", "-hash", "sha256", "pipe:1"])
        }
        let originalHashes = try await hashes(quicktime)
        guard !sourceInfo.subtitleTracks.isEmpty, filtered.mediaInfo.subtitleTracks.isEmpty,
              filtered.mediaInfo.container == "MOV", filtered.mimeType == "video/quicktime",
              try await hashes(filtered.url) == originalHashes else { throw Failed(reason: "Failed lossless MOV/ADPCM subtitle removal") }
        print("PASS external captions end with the program on MKV, DTS-to-AC-3 and Samsung MP4, AC-3 5.1 stays multichannel, MOV retains original video/audio hashes")
    }

    static func testProbeSharing(_ directory: URL) async throws {
        let source = directory.appendingPathComponent("multi.mkv")
        let info = try await MediaTools.probe(source)
        let requests = SharedMediaRequests<String, MediaInfo>()
        let (started, notice) = AsyncStream<Void>.makeStream()
        let (release, gate) = AsyncStream<Void>.makeStream()
        let owner = Task {
            try await requests.value(for: source.path) {
                notice.yield()
                var iterator = release.makeAsyncIterator()
                _ = await iterator.next()
                try Task.checkCancellation()
                return info
            }
        }
        var first = started.makeAsyncIterator()
        _ = await first.next()

        let (joining, joined) = AsyncStream<Void>.makeStream()
        let sibling = Task {
            joined.yield()
            return try await requests.value(for: source.path) {
                throw Failed(reason: "A duplicate request started a second probe")
            }
        }
        var arrivals = joining.makeAsyncIterator()
        _ = await arrivals.next()
        sibling.cancel()
        do {
            _ = try await sibling.value
            throw Failed(reason: "Cancelled probe waiter returned a value")
        } catch is CancellationError {}
        gate.yield()
        guard try await owner.value == info else { throw Failed(reason: "Cancel affected a surviving probe waiter") }

        let (running, began) = AsyncStream<Void>.makeStream()
        let (stopped, stoppedNotice) = AsyncStream<Bool>.makeStream()
        let last = Task {
            try await requests.value(for: source.path) {
                began.yield()
                defer { stoppedNotice.yield(Task.isCancelled) }
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return info
            }
        }
        var active = running.makeAsyncIterator()
        _ = await active.next()
        last.cancel()
        do {
            _ = try await last.value
            throw Failed(reason: "Last cancelled waiter remained active")
        } catch is CancellationError {}
        var ended = stopped.makeAsyncIterator()
        guard await ended.next() == true else { throw Failed(reason: "Underlying probe ignored last waiter cancellation") }
        print("PASS independent cancellation for concurrent probe requests")
    }

    /// A stubborn, self-contained helper makes timeout, streaming rejection, and
    /// quit deterministic without starting an external encoder or leaving grandchildren.
    static func testWorkerLifecycle() async throws {
        let tool = URL(fileURLWithPath: CommandLine.arguments[0])
        let args = ["--test-worker"]
        do {
            _ = try await ToolCommand.run(tool, args, timeout: 3) { _ in throw Failed(reason: "Reject frame") }
            throw Failed(reason: "Invalid frame accepted")
        } catch let error as Failed where error.reason == "Reject frame" {}
        do {
            _ = try await ToolCommand.run(tool, args, timeout: 3, hashOutput: true) { line in
                if line == "progress=continue" { throw Failed(reason: "Reject progress") }
            }
            throw Failed(reason: "Worker ignored a rejected progress line while hashing")
        } catch let error as Failed where error.reason == "Reject progress" {}
        do {
            _ = try await ToolCommand.run(tool, args, timeout: 0.25)
            throw Failed(reason: "Worker ignored its deadline")
        } catch let error as MediaFailure where error.localizedDescription.contains("время") {}

        for diagnostic in ["h264_videotoolbox: compression session failed", "no space left on device"] {
            do {
                _ = try await ToolCommand.run(tool, ["--test-diagnostic", "h264_videotoolbox", diagnostic])
                throw Failed(reason: "Expected a failed media command")
            } catch let error as MediaFailure {
                guard !error.localizedDescription.contains("TEST_PRIVATE_PATH"),
                      !error.localizedDescription.contains(diagnostic),
                      error.canRetryWithSoftwareEncoder == diagnostic.hasPrefix("h264_videotoolbox") else {
                    throw Failed(reason: "Media tool diagnostics leaked or selected the wrong encoder fallback")
                }
            }
        }

        let (started, notice) = AsyncStream<Int32>.makeStream()
        let worker = Task {
            defer { notice.finish() }
            _ = try await ToolCommand.run(tool, args, timeout: 5) { value in
                if let pid = Int32(value) { notice.yield(pid) }
            }
        }
        var iterator = started.makeAsyncIterator()
        guard let pid = await iterator.next() else { throw Failed(reason: "Test worker failed to start") }
        ToolCommand.shutdown()
        do {
            try await worker.value
            throw Failed(reason: "Worker survived app shutdown")
        } catch is CancellationError {}
        guard kill(pid, 0) == -1, errno == ESRCH else { throw Failed(reason: "Orphaned media worker") }
        do {
            _ = try await ToolCommand.run(tool, args)
            throw Failed(reason: "Worker launched during shutdown")
        } catch is CancellationError {}
        print("PASS streaming rejection, deadline and shutdown terminate a worker that ignores SIGTERM")
    }

    static func main() async {
        UserDefaults.standard.register(defaults: [InterfaceLanguage.preferenceKey: InterfaceLanguage.russian.rawValue])
        if CommandLine.arguments.dropFirst().first == "--test-diagnostic", let detail = CommandLine.arguments.last {
            FileHandle.standardError.write(Data("TEST_PRIVATE_PATH: \(detail)\n".utf8))
            exit(1)
        }
        if CommandLine.arguments.dropFirst().first == "--test-worker" {
            signal(SIGTERM, SIG_IGN)
            FileHandle.standardOutput.write(Data("\(getpid())\n".utf8))
            FileHandle.standardError.write(Data("progress=continue\n".utf8))
            sleep(8)
            return
        }
        do {
            guard CommandLine.arguments.count >= 3 else { throw Failed(reason: "Expected fixture directory and native HDR clip") }
            let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            let native = URL(fileURLWithPath: CommandLine.arguments[2])
            let listDuration = try await MediaTools.listDuration(native)
            let nativeInfo = try await MediaTools.probe(native)
            guard nativeInfo.duration == listDuration else { throw Failed(reason: "List and full 4K HDR duration differ") }
            let directHDR = try await MediaTools.prepare(native, info: nativeInfo)
            guard nativeInfo.width == 3840, nativeInfo.height == 2160, nativeInfo.dynamicHDR10Plus,
                  directHDR.url == native, directHDR.scratchDirectory == nil, !directHDR.isRemuxed else {
                throw Failed(reason: "Native 2160p HDR10+ video should play directly from the original file")
            }
            print("PASS native 2160p HDR10+ direct playback without a temporary copy")
            try await checkPartialMKV(directory)
            try await checkProbeAndAudio(directory)
            try await checkSamsungAudioConversion(directory)
            try testHDRLabels()
            try await testLegacyFrameTiming(directory)
            try await testSamsungCopy(directory)
            try await checkMPEG4Tags(directory)
            try await checkCaptionPreservingAudioSelection(directory)
            try await testMovieIndex(directory)
            try await testSeek(directory)
            try await testExternalSRT(directory)
            try await testDisabledSubtitles(directory)
            try await testSubtitleSelection(directory)
            try await testMatroskaCaptionSeek(directory)
            try await testBitmapSubtitleSeek(directory)
            try await testTimelineAndCodecCompatibility(directory)
            for argument in CommandLine.arguments.dropFirst(3) {
                try await testDynamic(URL(fileURLWithPath: argument), directory: directory)
            }
            try await run(directory, name: "multi", hdr: false)
            try await run(directory, name: "hdr", hdr: true)
            let broken = directory.appendingPathComponent("broken.mkv")
            try Data("bad input".utf8).write(to: broken)
            var rejected = false
            do { _ = try await MediaTools.probe(broken) }
            catch { rejected = true }
            guard rejected else { throw Failed(reason: "Malformed input accepted") }
            let sdr = try await MediaTools.probe(directory.appendingPathComponent("bt709.mp4"))
            guard sdr.hdr == "SDR (BT.709)", sdr.samsungVideoMode == "SDR (BT.709)", !sdr.dolbyVision else {
                throw Failed(reason: "BT.709 SDR misclassified")
            }
            let avi = directory.appendingPathComponent("legacy.avi")
            let info = try await MediaTools.probe(avi)
            let direct = try await MediaTools.prepare(avi, info: info)
            guard info.container == "AVI", info.prefersS92CMP4(), direct.mimeType == "video/x-msvideo", direct.url == avi,
                  !direct.isRemuxed else { throw Failed(reason: "AVI direct transfer failed") }
            let legacy = try await MediaTools.prepare(avi, info: info, remux: true)
            defer { legacy.cleanup() }
            let legacyInfo = try await MediaTools.probe(legacy.url)
            guard legacyInfo.container == "MP4", legacyInfo.transfer == info.transfer,
                  legacyInfo.colorRange == info.colorRange, legacyInfo.audioTracks.first?.codec == "mp3" else {
                throw Failed(reason: "Untagged Xvid gained color tags")
            }
            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await MediaTools.prepare(avi, info: info, remux: true)
            }
            do {
                let media = try await cancelled.value
                media.cleanup()
                throw Failed(reason: "Cancellation not honored")
            } catch is CancellationError {}
            print("PASS malformed input, direct AVI, original Xvid/MP3 range signaling and cancellation")
            try await testProbeSharing(directory)
            try await testWorkerLifecycle()
            let workspace = try RemuxWorkspace.root.get()
            RemuxWorkspace.shutdown()
            guard !FileManager.default.fileExists(atPath: workspace.path) else { throw Failed(reason: "Shutdown left working files behind") }
        } catch {
            FileHandle.standardError.write(Data("FAIL: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
