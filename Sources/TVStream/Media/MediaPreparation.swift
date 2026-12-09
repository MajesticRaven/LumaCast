import Foundation

extension MediaTools {
    // Matroska can expose cover art as a video stream and lose its attached_pic
    // flag during stream copy. Preserve all other mapped streams in their order.
    static let excludeAttachedPictures = ["-map", "-0:v:disp:attached_pic?"]

    /// FFmpeg can automatically flag the first stream as default. Relative flags
    /// retain dispositions such as commentary while reproducing the source choice.
    static func audioDispositions(_ tracks: [MediaTrack], selected: Int?) -> [String] {
        tracks.enumerated().flatMap { offset, track in
            ["-disposition:a:\(offset)", selected != nil || track.isDefault ? "+default" : "-default"]
        }
    }

    static func matchesAudioSelection(_ tracks: [MediaTrack], output: [MediaTrack], selected: Int?) -> Bool {
        guard tracks.count == output.count else { return false }
        if selected != nil { return output.first?.isDefault == true }
        // MP4 muxers choose a primary sound track when the source declares none.
        return !tracks.contains(where: \.isDefault) || tracks.map(\.isDefault) == output.map(\.isDefault)
    }

    private static let hashCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 128
        return cache
    }()

    static func prepare(_ url: URL, info: MediaInfo, audioIndex: Int? = nil, remux: Bool = false, externalSubtitle: URL? = nil,
                        includeSubtitles: Bool = false, subtitleIndex: Int? = nil, convertAudioForSamsung: Bool = false,
                        progress: (@Sendable (Double) -> Void)? = nil) async throws -> PreparedMedia {
        try Task.checkCancellation()
        let audio = try PreparedAudio(info, selected: audioIndex, convertForSamsung: convertAudioForSamsung)
        let mappedAudio = audio.tracks
        let selectTrack = audioIndex != nil && info.audioTracks.count > 1
        let captions = try await PreparedSubtitles(info: info, enabled: includeSubtitles, selected: subtitleIndex, externalURL: externalSubtitle)
        let srt = captions.external
        defer { srt?.cleanup() }
        let removeEmbedded = captions.tracks.isEmpty && !info.subtitleTracks.isEmpty
        let changeCaptions = removeEmbedded || captions.requiresRemux(of: info)
        if !remux && !selectTrack && srt == nil && !changeCaptions && !convertAudioForSamsung {
            return PreparedMedia(url: url, mimeType: info.mimeType, isRemuxed: false, subtitleNotice: nil, mediaInfo: info, scratchDirectory: nil)
        }
        let nativeTrackHint = removeEmbedded
            ? L10n.text("Turn on subtitles and choose “Play Original.”")
            : L10n.text("Choose “Play Original” from the video menu.")
        if info.dolbyVision {
            let required = ["dv_profile", "dv_level", "rpu_present_flag", "el_present_flag", "bl_present_flag", "dv_bl_signal_compatibility_id"]
            guard required.allSatisfy({ info.dolbyConfiguration[$0] != nil }),
                  ["h264", "hevc", "av1"].contains(info.videoCodec) else {
                throw MediaFailure(L10n.text("Could not verify the Dolby Vision profile. \(nativeTrackHint)"))
            }
            guard info.videoStreamCount == 1 else {
                throw MediaFailure(L10n.text("This Dolby Vision file has related video tracks that must be sent together. \(nativeTrackHint)"))
            }
        }

        let ffmpeg = try executable("ffmpeg")
        let fm = FileManager.default
        let directory = try RemuxWorkspace.directory()
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let disk = try fm.attributesOfFileSystem(forPath: directory.path)
            if let free = (disk[.systemFreeSize] as? NSNumber)?.int64Value,
               free < Int64(size) + 32 * 1_024 * 1_024 {
                let requiredSpace = Int64(size).formatted(.byteCount(style: .file).locale(InterfaceLanguage.active.locale))
                throw MediaFailure(L10n.text("The temporary copy needs about \(requiredSpace). Free up space on your Mac."))
            }
            let keepingCaptions = !captions.tracks.isEmpty && selectTrack
            let preserveTracks = srt != nil || changeCaptions || convertAudioForSamsung || keepingCaptions || info.container == "MOV"
            func container(remux: Bool) -> (ext: String, kept: Bool) {
                if ["MKV", "MP4", "MOV"].contains(info.container),
                   (info.dolbyVision && selectTrack) || (preserveTracks && !remux) {
                    // QuickTime can retain codecs that cannot be carried in MP4.
                    return (info.container == "MKV" || !captions.allowsMP4 ? "mkv" : info.container.lowercased(), true)
                }
                let fitsMP4 = info.canCopyVideoToMP4 && audio.fitsMP4 && captions.allowsMP4
                return (fitsMP4 && (info.container != "MP4" || !remux) ? "mp4" : "mkv", false)
            }
            let (ext, keepContainer) = container(remux: remux)
            let usesMOVMuxer = ext == "mov" || ext == "mp4"
            try captions.validateSelection(mp4: usesMOVMuxer)
            let output = directory.appendingPathComponent("film." + ext)
            let aviTiming = info.container == "AVI" && info.videoCodec == "mpeg4"
            let unpacked = aviTiming && info.hasBFrames != false ? try await unpackedAVIIfNeeded(url, info: info, ffmpeg: ffmpeg, directory: directory,
                fileSize: Int64(size), freeSpace: (disk[.systemFreeSize] as? NSNumber)?.int64Value) : nil
            defer { if let unpacked { try? fm.removeItem(at: unpacked) } }
            // Send the original video packets to the hasher during this same remux pass.
            let verifyVideo = info.dolbyVision || info.dynamicHDR10Plus || (info.videoCodec == "hevc" && info.transfer == "smpte2084")
            let revision = verifyVideo ? try fileRevision(url) : nil
            let key = revision.map { "\($0):\(info.videoIndex):\(info.videoCodec)" as NSString }
            let cachedDigest = key.flatMap { hashCache.object(forKey: $0) }.map { $0 as Data }
            let hashOutput = verifyVideo && cachedDigest == nil ? videoHashOutput(info) : []
            var arguments = ["-hide_banner", "-nostdin", "-loglevel", "error", "-xerror",
                             "-progress", hashOutput.isEmpty ? "pipe:1" : "pipe:2", "-nostats"] + inputFlags
            // MPEG program streams can store only decode timestamps for reordered pictures.
            if aviTiming || info.container == "MPEG" { arguments += ["-fflags", "+genpts"] }
            arguments += ["-i", (unpacked ?? url).path] + (srt?.inputArguments ?? [])
            let keepAllVideo = keepContainer && changeCaptions
            if keepAllVideo {
                arguments += ["-map", "0:v"] + excludeAttachedPictures
            } else {
                arguments += ["-map", "0:\(info.videoIndex)"]
            }
            for track in mappedAudio { arguments += ["-map", "0:\(track.index)"] }
            arguments += captions.mappingArguments(mp4: usesMOVMuxer)
            arguments += ["-map_metadata", "0", "-map_chapters", "0", "-c", "copy"]
            if convertAudioForSamsung { arguments += audio.encoderArguments }
            arguments += captions.outputArguments(mp4: usesMOVMuxer)
            arguments += audioDispositions(mappedAudio, selected: audioIndex)
            // Give the Matroska writer time to drain copied H.264 packets while
            // the AC-3 encoder works on the next frames of the selected 5.1 dub.
            if ext == "mkv", convertAudioForSamsung, mappedAudio.first?.samsungOutputCodec == "ac3",
               info.videoStreamCount == 1, info.videoCodec == "h264", !verifyVideo {
                arguments += ["-thread_queue_size", "64"]
            }
            if info.dolbyVision { arguments += ["-strict", "unofficial"] } // permit writing the dvcC/dvvC configuration
            // Forcing an nclx box into untagged AVI makes FFmpeg invent a
            // limited-range flag. Preserve the absence of source color tags.
            let colorTagged = [info.transfer, info.colorPrimaries, info.colorMatrix, info.colorRange]
                .contains { !$0.isEmpty && $0 != "unknown" && $0 != "reserved" }
            if usesMOVMuxer && !keepAllVideo {
                if info.dolbyVision, ["MP4", "MOV"].contains(info.container), info.videoTag.count == 4 {
                    arguments += ["-tag:v:0", info.videoTag]
                } else if info.videoCodec == "hevc" { arguments += ["-tag:v:0", "hvc1"] }
            }

            let index = movieIndexReservation(duration: info.duration, video: keepAllVideo ? info.videoStreamCount : 1,
                                             audio: mappedAudio.count, subtitles: captions.tracks.count + (srt == nil ? 0 : 1), mediaBytes: Int64(size))
            let sourceDigest = try await encodeMovie(ffmpeg, arguments: arguments, output: output, indexReservation: index,
                                                     writeColor: colorTagged, videoHashOutput: hashOutput, duration: info.duration, progress: progress)
            let outputRevision = verifyVideo ? try fileRevision(output) : nil
            let result = try await probe(output)
            guard info.videoCodec == result.videoCodec, info.width == result.width, info.height == result.height,
                  info.pixelFormat == result.pixelFormat, info.transfer == result.transfer,
                  info.colorPrimaries == result.colorPrimaries, info.colorMatrix == result.colorMatrix,
                  info.colorRange == result.colorRange, info.dynamicHDR10Plus == result.dynamicHDR10Plus,
                  info.hdrMetadata == result.hdrMetadata, info.dolbyVision == result.dolbyVision,
                  info.dolbyConfiguration == result.dolbyConfiguration,
                  !(info.dolbyVision && info.container == "MP4" && usesMOVMuxer && info.videoTag != result.videoTag),
                  audio.matches(result.audioTracks),
                  !convertAudioForSamsung || info.duration <= 0 || abs(info.duration - result.duration) < 1.5,
                  !keepAllVideo || result.videoStreamCount == info.videoStreamCount,
                  captions.matches(result.subtitleTracks, mp4: usesMOVMuxer) else {
                throw MediaFailure(L10n.text("The tracks or color changed in the copy. \(nativeTrackHint)"))
            }
            // Dynamic metadata may begin after the sampled frames. Compare the entire
            // encoded HEVC HDR track, including every SEI, independent of its container.
            if let revision, let key {
                let expected = cachedDigest ?? sourceDigest
                let verify = ["-hide_banner", "-nostdin", "-loglevel", "error"] + inputFlags + ["-i", output.path]
                let actual = try await ToolCommand.run(ffmpeg, verify + videoHashOutput(result), hashOutput: true)
                guard try fileRevision(url) == revision, try fileRevision(output) == outputRevision else {
                    throw MediaFailure(L10n.text("The file changed during verification. Open it again."))
                }
                guard !expected.isEmpty, expected == actual else {
                    throw MediaFailure(L10n.text("Could not preserve HDR in the copy. \(nativeTrackHint)"))
                }
                if cachedDigest == nil {
                    hashCache.setObject(expected as NSData, forKey: key)
                }
            }
            try Task.checkCancellation()
            progress?(1)
            return PreparedMedia(url: output, mimeType: result.mimeType, isRemuxed: true, subtitleNotice: captions.notice(mp4: usesMOVMuxer),
                                 mediaInfo: result, scratchDirectory: directory, allowsContainerRetry: !remux && ext != container(remux: true).ext)
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }

    private static func videoHashOutput(_ info: MediaInfo) -> [String] {
        var arguments = ["-map", "0:\(info.videoIndex)", "-c", "copy"]
        if ["hevc", "h264"].contains(info.videoCodec) {
            arguments += ["-bsf:v", info.videoCodec + "_mp4toannexb"]
        }
        return arguments + ["-f", "data", "pipe:1"]
    }
}
