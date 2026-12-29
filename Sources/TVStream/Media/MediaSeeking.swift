import Foundation

extension MediaTools {
    /// Build an indexed, seekable suffix if a renderer rejects AVTransport.Seek.
    /// The returned origin maps the new media clock to the full asset's clock.
    static func slice(_ prepared: PreparedMedia, at seconds: Double, duration: Double,
                      progress: (@Sendable (Double) -> Void)? = nil) async throws -> (media: PreparedMedia, start: Double) {
        try Task.checkCancellation()
        let input = prepared.mediaInfo
        let length = input.duration > 0 ? input.duration : duration
        guard seconds.isFinite, length.isFinite, length > 0 else {
            throw MediaFailure(L10n.text("Could not determine where to seek in this file."))
        }
        let target = max(0, min(seconds, max(0, length - 0.25)))
        func fromBeginning() -> (media: PreparedMedia, start: Double) {
            (PreparedMedia(url: prepared.url, mimeType: prepared.mimeType, isRemuxed: prepared.isRemuxed,
                           subtitleNotice: prepared.subtitleNotice, mediaInfo: input, scratchDirectory: nil), 0)
        }
        if target <= 0.01 { return fromBeginning() }
        if input.dolbyVision && input.videoStreamCount > 1 {
            throw MediaFailure(L10n.text("Seeking in Dolby Vision with multiple video tracks requires a compatible TV. You can play from the beginning."))
        }
        let ffmpeg = try executable("ffmpeg"), ffprobe = try executable("ffprobe")
        let absoluteTarget = target + input.timelineStart
        // An early server seek can land on the very first picture. Reuse the
        // complete movie rather than rewrite the same footage just to restart it.
        if target <= 15, length >= 60, input.videoStreamCount == 1,
           ["MKV", "MP4", "MOV"].contains(input.container) {
            let startsAtBeginning = try? await targetIsInFirstGOP(ffprobe, url: prepared.url, info: input, target: absoluteTarget)
            try Task.checkCancellation()
            if startsAtBeginning == true { return fromBeginning() }
        }
        // Some demuxers seek by packet or edit unit. A stream copy from that point
        // can jump to the next keyframe, skipping the bookmark.
        let programStream = input.container == "MPEG"
        let timingFlags = programStream ? ["-fflags", "+genpts"] : []
        let sourceKeys: [VideoPacket]
        var inputSeek = target
        var outputSeek: Double?
        if programStream || ["MPEG-TS", "IVF", "MXF"].contains(input.container) {
            sourceKeys = try await precedingKeys(ffprobe, url: prepared.url, info: input, target: absoluteTarget, flags: timingFlags)
            guard let key = sourceKeys.last else { throw MediaFailure(L10n.text("No keyframe was found at this time. Try a different position.")) }
            if key.time > absoluteTarget { return fromBeginning() }
            let byPresentationTime = input.container == "IVF" || input.container == "MXF"
            inputSeek = max(0, (byPresentationTime ? key.time : key.decodeTime) - input.timelineStart - 1.0 / 90_000)
            if programStream {
                // Seeking into a PES can expose a partial MP2/AC-3 audio frame.
                // Demux a short preroll to reach a complete packet before the cut.
                let prerollStart = max(0, inputSeek - 2)
                outputSeek = inputSeek - prerollStart
                inputSeek = prerollStart
            }
        } else {
            sourceKeys = []
        }
        let seekInput = inputFlags + timingFlags + ["-ss", String(inputSeek), "-noaccurate_seek", "-i", prepared.url.path]
        let captionFrame = input.container == "MKV" && !input.subtitleTracks.isEmpty
            ? try await seekFrame(ffmpeg, input: seekInput, videoIndex: input.videoIndex) : nil
        var bitmapEpochs: [Int: Double] = [:]
        var subtitleNotice = prepared.subtitleNotice
        if let captionFrame {
            let tracks = Set(input.subtitleTracks.filter { $0.codec == "hdmv_pgs_subtitle" }.map(\.index))
            if !tracks.isEmpty {
                let bitmaps = try await bitmapSubtitleEpochs(ffprobe, url: prepared.url, tracks: tracks, cut: captionFrame.time)
                bitmapEpochs = bitmaps.epochs
                if bitmaps.incomplete {
                    let notice = L10n.text("Could not restore some bitmap subtitles after seeking.")
                    subtitleNotice = [subtitleNotice, notice].compactMap { $0 }.joined(separator: " ")
                }
            }
        }
        let directory = try RemuxWorkspace.directory()
        do {
            let extensions = ["MKV": "mkv", "MP4": "mp4", "MOV": "mov", "3GP": "3gp", "3G2": "3g2",
                              "AVI": "avi", "WebM": "webm", "MPEG-TS": "ts"]
            let ext = extensions[input.container] ?? "mkv"
            let url = directory.appendingPathComponent("film." + ext)
            var args = ["-hide_banner", "-nostdin", "-loglevel", "error", "-xerror", "-nostats", "-progress", "pipe:1"]
            if captionFrame != nil {
                // Give both inputs the same clock, including the usual chapter shift.
                let shift = ["-itsoffset", String(-absoluteTarget)]
                args += ["-copyts"] + shift + seekInput
                args += inputFlags + shift + ["-vn", "-an", "-dn", "-i", prepared.url.path]
            } else {
                args += seekInput
            }
            if let outputSeek { args += ["-ss", String(outputSeek)] }
            args += ["-map", "0"]
            if programStream { args += ["-map", "-0:d?"] } // DVD navigation packets are not media tracks.
            args += excludeAttachedPictures
            if let captionFrame {
                // Matroska seeks past cues that began before the keyframe. Copy them
                // from the unseeked input and shorten only cues still visible at the cut.
                let cut = captionFrame.time - absoluteTarget
                args += ["-map", "-0:s", "-map", "1:s"]
                for (index, track) in input.subtitleTracks.enumerated() {
                    let epoch = bitmapEpochs[track.index].map { $0 - absoluteTarget }
                    args += ["-bsf:s:\(index)", captionSeekFilter(cut: cut, epoch: epoch, end: length - target)]
                }
            }
            args += ["-map_metadata", "0", "-map_chapters", "0", "-c", "copy", "-copy_unknown", "-avoid_negative_ts", "make_zero"]
            if input.dolbyVision { args += ["-strict", "unofficial"] }
            if ["mp4", "mov", "3gp", "3g2"].contains(ext) {
                // MP4 subtitle tracks include long empty samples. Copying one from
                // before the cut preserves its entire duration and delays later cues.
                for (index, track) in input.subtitleTracks.enumerated() where track.codec == "mov_text" {
                    args += ["-c:s:\(index)", "mov_text"]
                }
                if input.videoTag.count == 4 { args += ["-tag:v:0", input.videoTag] }
            }
            let fileSize = try prepared.url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            // Stream copies approximate the original bit rate. VBR and the keyframe
            // before the requested time can change the actual size; check as it grows.
            let fraction = max(0, 1 - inputSeek / length)
            let estimatedBytes = EncodingDiskSpace.estimate(source: Int64(fileSize), fraction: fraction)
            let remaining = max(1, length - inputSeek)
            let index = movieIndexReservation(duration: remaining, video: input.videoStreamCount, audio: input.audioTracks.count,
                                             subtitles: input.subtitleTracks.count, mediaBytes: estimatedBytes)
            try await encodeMovie(ffmpeg, arguments: args, output: url, indexReservation: index,
                                  estimatedOutputBytes: estimatedBytes, duration: remaining, progress: progress)
            let output = try await probe(url)
            // All video/audio/subtitle streams were mapped. Validate the copied
            // stream descriptors, including original Dolby config and ISO tag.
            guard output.videoCodec == input.videoCodec, output.videoStreamCount == input.videoStreamCount,
                  output.pixelFormat == input.pixelFormat, output.width == input.width, output.height == input.height,
                  output.transfer == input.transfer, output.colorPrimaries == input.colorPrimaries,
                  output.colorRange == input.colorRange, output.colorMatrix == input.colorMatrix,
                  output.dolbyVision == input.dolbyVision, output.dolbyConfiguration == input.dolbyConfiguration,
                  !input.dynamicHDR10Plus || output.dynamicHDR10Plus, output.hdrMetadata == input.hdrMetadata,
                  !input.dolbyVision || input.container != "MP4" || input.videoTag == output.videoTag,
                  input.audioTracks.map(\.codec) == output.audioTracks.map(\.codec),
                  input.audioTracks.map(\.language) == output.audioTracks.map(\.language),
                  input.audioTracks.map(\.channels) == output.audioTracks.map(\.channels),
                  input.subtitleTracks.map(\.codec) == output.subtitleTracks.map(\.codec),
                  input.subtitleTracks.map(\.language) == output.subtitleTracks.map(\.language) else {
                throw MediaFailure(L10n.text("Could not preserve the original tracks or video color while seeking."))
            }

            // Verify the actual first keyframe by its compressed bytes. In MP4,
            // B-frame reordering or audio preroll can give this frame a positive PTS.
            // The playback origin must account for that delay on the destination.
            let outputPackets = try await videoPackets(ffprobe, url: url, index: output.videoIndex, interval: "%+#4")
            guard let first = outputPackets.first, first.key else {
                throw MediaFailure(L10n.text("Could not verify the first frame after seeking. Try a different position."))
            }
            let keyTime: Double?
            if let captionFrame {
                keyTime = captionFrame.hash == first.hash && captionFrame.time <= absoluteTarget + 0.15 ? captionFrame.time : nil
            } else {
                var candidates = sourceKeys
                if candidates.isEmpty {
                    candidates = try await videoPackets(ffprobe, url: prepared.url, index: input.videoIndex,
                                                        interval: "\(absoluteTarget)%+#6")
                }
                if !candidates.contains(where: { $0.key && $0.hash == first.hash }) {
                    // Indexes can choose neighboring GOPs depending on the default seek stream.
                    let searchStart = max(input.timelineStart, absoluteTarget - 10)
                    candidates = try await videoPackets(ffprobe, url: prepared.url, index: input.videoIndex,
                                                        interval: "\(searchStart)%\(absoluteTarget + 1)")
                }
                let latestTime = sourceKeys.isEmpty ? absoluteTarget + 0.15 : absoluteTarget
                let matching = candidates.filter { $0.key && $0.hash == first.hash && $0.time <= latestTime }
                keyTime = matching.max(by: { $0.time < $1.time })?.time
            }
            guard let keyTime else {
                throw MediaFailure(L10n.text("Could not locate the selected time in the original video. Try a different position."))
            }
            let start = max(0, keyTime - input.timelineStart - (first.time - output.timelineStart))
            try Task.checkCancellation()
            progress?(1)
            return (PreparedMedia(url: url, mimeType: output.mimeType, isRemuxed: true, subtitleNotice: subtitleNotice,
                                  mediaInfo: output, scratchDirectory: directory), start)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private static func captionSeekFilter(cut: Double, epoch: Double?, end: Double) -> String {
        let ticks = "round(\(cut)/TB)"
        if let epoch {
            // PGS display sets reuse the epoch's objects and palettes. Replay that
            // chain in packet order one tick before the picture so the last state
            // (including a clear set) is decoded for the first frame.
            let next = "if(eq(NEXT_PTS,NOPTS),round(\(end)/TB),NEXT_PTS)"
            let infer = "setts=duration='if(gt(DURATION,0),DURATION,max(0,\(next)-PTS))'"
            let start = "if(lte(PTS,\(ticks)),\(ticks)-1,PTS)"
            // Write an explicit duration for replayed state. Matroska may otherwise
            // infer a later duration for a zero-duration packet at the same timestamp.
            let duration = "if(lte(PTS,\(ticks)),max(1,DURATION+PTS-\(start)),DURATION)"
            let clip = "setts=pts='\(start)':dts='\(start)':duration='\(duration)'"
            return "noise=amount=0:drop='lt(pts,round(\(epoch)/tb))',\(infer),\(clip)"
        }
        let point = "round(\(cut)/tb)"
        let duration = "max(0,DURATION-max(0,\(ticks)-PTS))"
        let clip = "setts=pts='max(PTS,\(ticks))':dts='max(DTS,\(ticks))':duration='\(duration)'"
        return "noise=amount=0:drop='lt(pts,\(point))*lte(pts+max(0,duration),\(point))',\(clip)"
    }

    private static func bitmapSubtitleEpochs(_ ffprobe: URL, url: URL, tracks: Set<Int>, cut: Double)
        async throws -> (epochs: [Int: Double], incomplete: Bool) {
        let scan = BitmapSubtitleEpochs(tracks: tracks, cut: cut)
        // Subtitle packets remain in demux order. Read only through the cut plus a
        // small interleave margin and stream the fixed-width hex lines without storing packets.
        let args = ["-v", "error"] + inputFlags + ["-select_streams", "s", "-read_intervals", "%\(cut + 1)",
            "-show_packets", "-show_data", "-show_entries", "packet=stream_index,pts_time,data", "-of", "default", url.path]
        do {
            _ = try await ToolCommand.run(ffprobe, args, timeout: 35) { line in scan.receive(line) }
            return (scan.epochs, scan.seenBeforeCut.contains { scan.epochs[$0] == nil })
        } catch {
            try Task.checkCancellation()
            return ([:], true)
        }
    }

    // ToolCommand supplies lines on one reader and finishes before the scan is read.
    private final class BitmapSubtitleEpochs: @unchecked Sendable {
        let tracks: Set<Int>
        let cut: Double
        private var stream: Int?
        private var time: Double?
        private(set) var epochs: [Int: Double] = [:]
        private(set) var seenBeforeCut: Set<Int> = []

        init(tracks: Set<Int>, cut: Double) {
            self.tracks = tracks
            self.cut = cut
        }

        func receive(_ line: String) {
            if line == "[PACKET]" {
                stream = nil
                time = nil
            } else if line.hasPrefix("stream_index=") {
                stream = Int(line.dropFirst("stream_index=".count))
            } else if line.hasPrefix("pts_time=") {
                time = Double(line.dropFirst("pts_time=".count))
            } else if line.hasPrefix("00000000: "), let stream, tracks.contains(stream), let time, time <= cut {
                seenBeforeCut.insert(stream)
                // A Presentation Composition Segment (0x16) starts the display set.
                // Its composition state at byte 10 marks a self-contained epoch (0x80).
                let words = line.dropFirst("00000000: ".count).split(separator: " ", maxSplits: 6)
                if words.count >= 6, words[0].hasPrefix("16"), words[5].hasPrefix("80") {
                    epochs[stream] = time
                }
            }
        }
    }

    private static func seekFrame(_ ffmpeg: URL, input: [String], videoIndex: Int) async throws -> (time: Double, hash: String) {
        // Use the same input seek as the stream copy. The demuxer's index alone
        // can name a different packet than the first video packet FFmpeg copies.
        let args = ["-nostdin", "-v", "error", "-copyts"] + input + ["-map", "0:\(videoIndex)", "-frames:v", "1",
            "-c", "copy", "-f", "framehash", "-hash", "sha256", "pipe:1"]
        let data = try await ToolCommand.run(ffmpeg, args, timeout: 35)
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        let base = lines.first(where: { $0.hasPrefix("#tb 0: ") })?.dropFirst(7).split(separator: "/") ?? []
        let fields = lines.first(where: { !$0.hasPrefix("#") })?.components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? []
        guard base.count == 2, let numerator = Double(base[0]), let denominator = Double(base[1]), denominator > 0,
              fields.count == 6, let pts = Double(fields[2]), pts.isFinite else {
            throw MediaFailure(L10n.text("Could not verify the first frame after seeking. Try a different position."))
        }
        return (pts * numerator / denominator, "SHA256:" + fields[5])
    }

    private struct VideoPacket {
        let hash: String
        let time: Double
        let decodeTime: Double
        let key: Bool
    }

    private static func targetIsInFirstGOP(_ ffprobe: URL, url: URL, info: MediaInfo, target: Double) async throws -> Bool {
        // Read only packet headers from the actual start. A sparse seek index can
        // return the first cluster even if it contains several random-access pictures.
        let args = ["-v", "error"] + inputFlags + ["-select_streams", String(info.videoIndex),
            "-read_intervals", "%\(target + 1)", "-show_packets", "-show_entries", "packet=pts_time,flags",
            "-of", "json", url.path]
        let data = try await ToolCommand.run(ffprobe, args, timeout: 1)
        guard let packets = try json(data)["packets"] as? [Fields], let first = packets.first,
              (first["flags"] as? String)?.contains("K") == true,
              let initial = (first["pts_time"] as? String).flatMap(Double.init),
              // AC-3 encoder priming can put audio 5 ms ahead of the first picture.
              abs(initial - info.timelineStart) <= 0.01, initial <= target else { return false }
        var reachedTarget = false
        for packet in packets.dropFirst() {
            guard let stamp = (packet["pts_time"] as? String).flatMap(Double.init), stamp.isFinite,
                  let flags = packet["flags"] as? String else { return false }
            if flags.contains("K"), stamp <= target { return false }
            if stamp >= target { reachedTarget = true }
        }
        return reachedTarget
    }

    private static func precedingKeys(_ ffprobe: URL, url: URL, info: MediaInfo,
                                      target: Double, flags: [String]) async throws -> [VideoPacket] {
        var end = target + 1
        var span = 12.0
        repeat {
            let start = max(info.timelineStart, end - span)
            // At the beginning omit the seek: the first DTS may precede the
            // container start time, especially when AAC and B-frames are present.
            let interval = (start == info.timelineStart ? "" : String(start)) + "%" + String(end)
            let packets = try await videoPackets(ffprobe, url: url, index: info.videoIndex, interval: interval, flags: flags)
            let keys = packets.filter { $0.key && $0.time <= target }.sorted { $0.time < $1.time }
            if !keys.isEmpty { return keys }
            if start == info.timelineStart {
                // The requested time can lie in leading audio before the first picture.
                return Array(packets.lazy.filter(\.key).prefix(1))
            }
            // Overlap covers demuxers that land a few packets after a seek.
            end = start + 1
            span = min(30, span * 2)
        } while !Task.isCancelled
        throw CancellationError()
    }

    private static func videoPackets(_ ffprobe: URL, url: URL, index: Int, interval: String, flags: [String] = []) async throws -> [VideoPacket] {
        let args = ["-v", "error"] + inputFlags + flags + ["-select_streams", String(index), "-read_intervals", interval,
            "-show_packets", "-show_data_hash", "sha256", "-show_entries", "packet=flags,pts_time,dts_time,data_hash",
            "-of", "json", url.path]
        let data = try await ToolCommand.run(ffprobe, args, timeout: 35)
        let packets = try json(data)["packets"] as? [Fields] ?? []
        return packets.compactMap { packet in
            guard let hash = packet["data_hash"] as? String,
                  let stamp = (packet["pts_time"] as? String).flatMap(Double.init) ?? (packet["dts_time"] as? String).flatMap(Double.init),
                  stamp.isFinite else { return nil }
            let decodeTime = (packet["dts_time"] as? String).flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil }
            return VideoPacket(hash: hash, time: stamp, decodeTime: decodeTime ?? stamp, key: (packet["flags"] as? String)?.contains("K") == true)
        }
    }
}
