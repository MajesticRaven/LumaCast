import Foundation

extension MediaInfo {
    // An SDR compatibility copy preserves source geometry. Professional formats
    // with ambiguous transfer metadata can contain scene-log or HDR footage.
    private static let compatibleSDRCodecs: Set<String> = [
        "h264", "hevc", "av1", "vp8", "vp9", "mpeg1video", "mpeg2video", "mpeg4",
        "msmpeg4v1", "msmpeg4v2", "msmpeg4v3", "wmv1", "wmv2", "wmv3", "vc1",
        "flv1", "vp6", "vp6f", "theora", "h263", "h263p", "svq1", "svq3",
        "rv10", "rv20", "rv30", "rv40", "mjpeg", "prores", "dnxhd", "ffv1"
    ]
    private static let sdrColorTags: Set<String> = ["bt709", "bt470m", "bt470bg", "smpte170m", "smpte240m"]
    private static let unspecifiedColor: Set<String> = ["", "unknown", "unspecified", "reserved"]

    var supportsSamsungCompatibilityCopy: Bool {
        guard videoStreamCount == 1, !hasComplexPresentation, width > 0, height > 0,
              width <= 3840, height <= 2160, let rate = compatibilityFrameRate, rate > 0, rate <= 60,
              width.isMultiple(of: 2), height.isMultiple(of: 2), !dolbyVision, !dynamicHDR10Plus, hdrMetadata.isEmpty,
              Self.compatibleSDRCodecs.contains(videoCodec),
              [transfer, colorPrimaries, colorMatrix].allSatisfy({ Self.sdrColorTags.contains($0) || Self.unspecifiedColor.contains($0) }) else {
            return false
        }
        switch pixelFormat {
        case "yuv420p", "yuv422p", "yuv444p", "yuvj420p", "yuvj422p", "yuvj444p", "yuv410p", "yuv411p":
            return (bitDepth ?? 8) <= 8
        case "yuv420p10le", "yuv422p10le", "yuv444p10le", "yuv420p10be", "yuv422p10be", "yuv444p10be":
            return bitDepth == 10 && Self.sdrColorTags.contains(transfer) && Self.sdrColorTags.contains(colorPrimaries)
        default:
            return false
        }
    }

    fileprivate func preservesSDRColor(of source: MediaInfo) -> Bool {
        let tags = zip([source.transfer, source.colorPrimaries, source.colorMatrix], [transfer, colorPrimaries, colorMatrix])
        guard tags.allSatisfy({ Self.unspecifiedColor.contains($0.0) || $0.0 == $0.1 }) else { return false }
        if source.colorRange == "pc" { return colorRange == "pc" }
        return source.colorRange != "tv" || colorRange != "pc"
    }
}

extension MediaTools {
    /// Encode a bounded SDR compatibility copy for a renderer that cannot decode the selected source.
    static func samsungCompatibilityCopy(_ source: URL, info: MediaInfo, audioIndex: Int?, externalSubtitle: URL?,
                                         includeSubtitles: Bool = false, subtitleIndex: Int? = nil,
                                         progress: @escaping @Sendable (Double) -> Void) async throws -> PreparedMedia {
        try Task.checkCancellation()
        guard info.supportsSamsungCompatibilityCopy else { throw MediaFailure(L10n.text("Could not find a compatible mode that preserves the picture for this video.")) }
        let audio = try info.audioForPreparation(audioIndex)
        let captions = try await PreparedSubtitles(info: info, enabled: includeSubtitles, selected: subtitleIndex,
                                                  externalURL: externalSubtitle)
        let srt = captions.external
        defer { srt?.cleanup() }
        let mp4 = captions.allowsMP4
        try captions.validateSelection(mp4: mp4)
        if captions.notice(mp4: mp4) != nil {
            throw MediaFailure(L10n.text("Could not keep all enabled subtitles. Choose another track or an SRT file, or turn off subtitles."))
        }
        let directory = try RemuxWorkspace.directory()
        do {
            let output = directory.appendingPathComponent(mp4 ? "film.mp4" : "film.mkv")
            let ffmpeg = try executable("ffmpeg")
            let workers = String(min(4, max(1, ProcessInfo.processInfo.activeProcessorCount - 1)))
            var input = ["-hide_banner", "-nostdin", "-loglevel", "error", "-nostats", "-progress", "pipe:1",
                         "-filter_threads", workers, "-threads:v", workers, "-noautorotate"] + inputFlags
            input += ["-i", source.path] + (srt?.inputArguments ?? []) + ["-map", "0:\(info.videoIndex)"]
            for track in audio { input += ["-map", "0:\(track.index)"] }
            input += captions.mappingArguments(mp4: mp4)
            input += ["-map_metadata", "0", "-map_chapters", "0", "-vf", "format=yuv420p", "-fps_mode:v", "passthrough", "-enc_time_base:v", "demux",
                      "-force_key_frames", "expr:gte(t,n_forced*2)", "-c:s", "copy", "-c:t", "copy"]
            for (index, track) in audio.enumerated() {
                if track.codec == "aac", track.audioProfile == "LC", let rate = track.sampleRate,
                   (8_000...48_000).contains(rate), track.channels == track.samsungOutputChannels {
                    input += ["-c:a:\(index)", "copy"]
                } else {
                    input += track.samsungAACEncoderArguments(outputIndex: index)
                }
            }
            input += audioDispositions(audio, selected: audioIndex)
            input += captions.outputArguments(mp4: mp4)
            let bitrate = Int(min(24_000_000, max(2_500_000, Double(info.width) * Double(info.height) * 7)))
            let sourceBytes = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let estimate = EncodingDiskSpace.estimate(source: Int64(sourceBytes), duration: info.duration,
                                                      bitrate: Double(bitrate) + Double(audio.count) * 384_000)
            let hardware = ["-c:v", "h264_videotoolbox", "-allow_sw", "0", "-profile:v", "high", "-b:v", String(bitrate), "-maxrate:v", "48M"]
            let software = ["-c:v", "libx264", "-profile:v", "high", "-preset", "veryfast", "-crf", "18", "-maxrate:v", "48M",
                            "-bufsize:v", "60M", "-threads:v", workers]
            func encode(_ options: [String]) async throws {
                // Faststart relocates the finished MP4 index. An underestimated
                // front reservation would force encoding the entire movie twice.
                try await encodeMovie(ffmpeg, arguments: input + options, output: output, indexReservation: nil,
                                      estimatedOutputBytes: estimate, duration: info.duration, progress: progress)
            }
            do { try await encode(hardware) }
            catch {
                try Task.checkCancellation()
                guard (error as? MediaFailure)?.canRetryWithSoftwareEncoder == true else { throw error }
                try await encode(software)
            }
            let result = try await probe(output)
            func squareIfUnknown(_ ratio: String?) -> String {
                guard let ratio, !["", "N/A", "0:1"].contains(ratio) else { return "1:1" }
                return ratio
            }
            guard result.videoCodec == "h264", result.container == (mp4 ? "MP4" : "MKV"), result.width == info.width, result.height == info.height,
                  squareIfUnknown(result.sampleAspectRatio) == squareIfUnknown(info.sampleAspectRatio),
                  result.videoStreamCount == 1, result.bitDepth == 8, !result.hasComplexPresentation,
                  result.preservesSDRColor(of: info),
                  result.audioTracks.allSatisfy({ $0.codec == "aac" && $0.audioProfile == "LC" }),
                  result.audioTracks.map(\.channels) == audio.map(\.samsungOutputChannels),
                  result.audioTracks.map(\.language) == audio.map(\.language),
                  matchesAudioSelection(audio, output: result.audioTracks, selected: audioIndex),
                  captions.matches(result.subtitleTracks, mp4: mp4),
                  info.duration <= 0 || abs(result.duration - info.duration) < 1.5 else {
                throw MediaFailure(L10n.text("Could not verify the video and tracks in the compatible copy. Choose the original file."))
            }
            try Task.checkCancellation()
            progress(1)
            return PreparedMedia(url: output, mimeType: result.mimeType, isRemuxed: false, subtitleNotice: nil,
                                 mediaInfo: result, scratchDirectory: directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
}
