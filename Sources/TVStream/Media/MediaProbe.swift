import Darwin
import Foundation
import OSLog

enum MediaTools {
    typealias Fields = [String: Any]
    private final class ProbeResult {
        let info: MediaInfo
        init(_ info: MediaInfo) { self.info = info }
    }
    private static let probeCache: NSCache<NSString, ProbeResult> = {
        let cache = NSCache<NSString, ProbeResult>()
        cache.countLimit = 256
        return cache
    }()
    private static let activeProbes = SharedMediaRequests<String, MediaInfo>()
    private static let durationCache: NSCache<NSString, NSNumber> = {
        let cache = NSCache<NSString, NSNumber>()
        cache.countLimit = 256
        return cache
    }()
    private static let activeDurations = SharedMediaRequests<String, Double>()
    // Opening a just-listed SDR file must not run ffprobe a second time for its tracks.
    private static let headerCache = RecentProbeHeaders()
    private static let activeHeaders = SharedMediaRequests<String, Data>()
    private static let diskCache: MediaProbeDiskCache? = {
        #if LUMACAST_MEDIA_TEST
        let caches = RemuxWorkspace.base.deletingLastPathComponent()
        #else
        guard Bundle.main.bundleIdentifier == "local.lumacast.player",
              let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        #endif
        return MediaProbeDiskCache(directory: caches.appendingPathComponent("LumaCast/MediaInfo-v1", isDirectory: true))
    }()
    private static let scratchPrefix = RemuxWorkspace.base.standardizedFileURL.path + "/"

    // mtime alone misses replacements and rewrites with a restored timestamp.
    // Include the suffix: the same underlying container can be advertised as MOV or MP4.
    static func fileRevision(_ url: URL) throws -> String {
        var s = stat()
        guard url.isFileURL, url.withUnsafeFileSystemRepresentation({ path in
            path.map { stat($0, &s) } == 0
        }), (s.st_mode & S_IFMT) == S_IFREG else {
            throw MediaFailure(L10n.text("Could not open the video file. Check whether it is available in Finder."))
        }
        guard s.st_size > 0 else {
            throw MediaFailure(L10n.text("The file is empty (0 bytes). Wait for the download to finish or choose another copy."))
        }
        return "\(s.st_dev):\(s.st_ino):\(s.st_size):\(s.st_mtimespec.tv_sec):\(s.st_mtimespec.tv_nsec):\(s.st_ctimespec.tv_sec):\(s.st_ctimespec.tv_nsec):\(url.pathExtension.lowercased())"
    }
    private static let dvKeys = ["dv_version_major", "dv_version_minor", "dv_profile", "dv_level",
        "rpu_present_flag", "el_present_flag", "bl_present_flag", "dv_bl_signal_compatibility_id", "dv_md_compression"]
    private static let dvTags: Set<String> = ["dvh1", "dvhe", "dvav", "dva1", "dav1", "dvv1", "dvw1"]
    private static let sideFields = dvKeys.joined(separator: ",") + ",side_data_type,red_x,red_y,green_x,green_y,blue_x,blue_y,white_point_x,white_point_y,min_luminance,max_luminance,max_content,max_average"

    private static func diskCache(for url: URL) -> MediaProbeDiskCache? {
        url.standardizedFileURL.path.hasPrefix(scratchPrefix) ? nil : diskCache
    }

    static func listDuration(_ url: URL) async throws -> Double {
        try Task.checkCancellation()
        let revision = try fileRevision(url)
        let key = revision as NSString
        if let full = probeCache.object(forKey: key) { return full.info.duration }
        if let value = durationCache.object(forKey: key) { return value.doubleValue }
        let value = try await activeDurations.value(for: revision) {
            if let full = probeCache.object(forKey: revision as NSString) { return full.info.duration }
            if let value = durationCache.object(forKey: revision as NSString) { return value.doubleValue }
            let disk = diskCache(for: url)
            let value: Double
            if let saved = await disk?.readDuration(revision) {
                try verifyRevision(revision, of: url)
                value = saved
            } else {
                try Task.checkCancellation()
                let header = try await readHeader(url, revision: revision)
                value = header.duration
                try Task.checkCancellation()
                await disk?.storeDuration(value, revision: revision, header: header.data)
            }
            try Task.checkCancellation()
            durationCache.setObject(NSNumber(value: value), forKey: revision as NSString)
            return value
        }
        try Task.checkCancellation()
        return value
    }

    static func probe(_ url: URL) async throws -> MediaInfo {
        try Task.checkCancellation()
        let revision = try fileRevision(url)
        if let cached = probeCache.object(forKey: revision as NSString) { return cached.info }
        let info = try await activeProbes.value(for: revision) {
            try await readMetadata(url, revision: revision)
        }
        try Task.checkCancellation()
        return info
    }

    static func readTrackLists(_ url: URL) async throws -> (audio: [MediaTrack], subtitles: [MediaTrack]) {
        try Task.checkCancellation()
        let revision = try fileRevision(url)
        if let info = probeCache.object(forKey: revision as NSString)?.info {
            return (info.audioTracks, info.subtitleTracks)
        }
        let disk = diskCache(for: url)
        let cached = await disk?.readProbe(revision)
        if case .full(let info) = cached {
            try verifyRevision(revision, of: url)
            return (info.audioTracks, info.subtitleTracks)
        }
        let header = try await readHeader(url, revision: revision, cached: cached)
        try verifyRevision(revision, of: url)
        if !header.fromDisk {
            await disk?.storeDuration(header.duration, revision: revision, header: header.data)
        }
        return (tracks(header.streams, kind: "audio"), tracks(header.streams, kind: "subtitle"))
    }

    private static func readMetadata(_ url: URL, revision: String) async throws -> MediaInfo {
        try Task.checkCancellation()
        if let cached = probeCache.object(forKey: revision as NSString) { return cached.info }
        let disk = diskCache(for: url)
        let cached = await disk?.readProbe(revision)
        if case .full(let info) = cached {
            try Task.checkCancellation()
            try verifyRevision(revision, of: url)
            probeCache.setObject(ProbeResult(info), forKey: revision as NSString)
            return info
        }
        let header = try await readHeader(url, revision: revision, cached: cached)
        let streams = header.streams
        let (videos, video, videoIndex) = header.selected
        let format = header.format
        let rawFormat = format["format_name"] as? String ?? ""
        let transfer = video["color_transfer"] as? String ?? ""
        let primaries = video["color_primaries"] as? String ?? ""
        let codec = video["codec_name"] as? String ?? ""
        let pixel = video["pix_fmt"] as? String ?? ""
        let rawDepth = integer(video["bits_per_raw_sample"])
        let depth = rawDepth.flatMap { $0 > 0 ? $0 : nil } ?? bitsPerComponent(pixel)
        let videoTag = video["codec_tag_string"] as? String ?? ""
        let duration = header.duration
        var sideData = video["side_data_list"] as? [Fields] ?? []
        // Some dual-track DV files describe their enhancement layer separately.
        let extraDV = videos.filter { integer($0["index"]) != videoIndex }.flatMap { $0["side_data_list"] as? [Fields] ?? [] }
        sideData += extraDV.filter { ($0["side_data_type"] as? String)?.lowercased().contains("dovi") == true }
        let hasDVTag = videos.contains { dvTags.contains(($0["codec_tag_string"] as? String ?? "").lowercased()) }
        // Matroska and MP4 can store mastering/SEI metadata on frames only.
        var completeSample = true
        var conflictingColors = false
        let inspectHDR = codec == "hevc" || codec == "av1" || transfer == "smpte2084" || transfer == "arib-std-b67" || hasDVTag
        // A QuickTime colr atom can contradict the ProRes frame headers. Sample
        // declared high-bit SDR candidates before trusting their TV conversion.
        let inspectSDR = depth == 10 && !transfer.isEmpty && !primaries.isEmpty
        if inspectHDR || inspectSDR {
            var packetLimit = inspectHDR ? "%+#48" : "%+#8"
            if duration > 60 {
                let count = inspectHDR ? 24 : 8
                packetLimit += ",\(duration / 3)%+#\(count),\(duration / 3 * 2)%+#\(count)"
            }
            let args = ["-v", "error", "-threads", "2"] + inputFlags + ["-select_streams", String(videoIndex),
                        "-read_intervals", packetLimit, "-show_frames", "-show_entries", "frame=media_type,color_transfer,color_primaries,color_space:frame_side_data=\(sideFields)", "-of", "json", url.path]
            if let sample = try? await ToolCommand.run(executable("ffprobe"), args, timeout: 20),
               let frames = (try? json(sample))?["frames"] as? [Fields], !frames.isEmpty {
                for frame in frames {
                    sideData.append(contentsOf: frame["side_data_list"] as? [Fields] ?? [])
                    for key in ["color_transfer", "color_primaries", "color_space"] {
                        if let actual = frame[key] as? String, actual != "unknown", actual != video[key] as? String {
                            conflictingColors = true
                        }
                    }
                }
            } else { completeSample = false }
            try Task.checkCancellation()
        }
        let classified = classifyHDR(sideData, transfer: transfer, primaries: primaries, dvTag: hasDVTag)
        let brand = (format["tags"] as? Fields)?["major_brand"] as? String
        let names = containerInfo(rawFormat, ext: url.pathExtension.lowercased(), brand: brand)
        let fields = video["field_order"] as? String ?? ""
        let hasAlpha = (video["tags"] as? Fields)?.contains { $0.key.lowercased() == "alpha_mode" && integer($0.value) == 1 } == true
        let protectedMetadata = ["display matrix", "stereo 3d", "spherical mapping", "icc profile"]
        let hasComplexPresentation = !completeSample || conflictingColors || !["", "unknown", "progressive"].contains(fields) || hasAlpha || sideData.contains {
            protectedMetadata.contains(($0["side_data_type"] as? String ?? "").lowercased())
        }
        let profile = video["profile"] as? String
        let info = MediaInfo(
            duration: duration, timelineStart: (format["start_time"] as? String).flatMap(Double.init) ?? 0,
            videoCodec: codec, videoProfile: profile == "unknown" ? nil : profile,
            videoLevel: integer(video["level"]).flatMap { $0 > 0 ? $0 : nil }, bitDepth: depth,
            container: names.name,
            width: integer(video["width"]) ?? 0, height: integer(video["height"]) ?? 0,
            sampleAspectRatio: video["sample_aspect_ratio"] as? String,
            audioTracks: tracks(streams, kind: "audio"), subtitleTracks: tracks(streams, kind: "subtitle"),
            videoIndex: videoIndex, pixelFormat: pixel, colorPrimaries: primaries,
            transfer: transfer, colorMatrix: video["color_space"] as? String ?? "",
            colorRange: video["color_range"] as? String ?? "",
            hdrMetadata: classified.statics, dolbyVision: classified.dolby, dolbyConfiguration: classified.config,
            videoStreamCount: videos.count, hasBFrames: integer(video["has_b_frames"]).map { $0 > 0 },
            videoTag: videoTag, dynamicHDR10Plus: classified.dynamic, mimeType: names.mime, hasComplexPresentation: hasComplexPresentation,
            compatibilityFrameRate: frameRate(video["avg_frame_rate"]) ?? frameRate(video["r_frame_rate"])
        )
        try verifyRevision(revision, of: url)
        if completeSample {
            probeCache.setObject(ProbeResult(info), forKey: revision as NSString)
            await disk?.store(info, revision: revision)
        }
        return info
    }

    private struct Header {
        let data: Data
        let fromDisk: Bool
        let streams: [Fields]
        let format: Fields
        let selected: (videos: [Fields], video: Fields, index: Int)
        var duration: Double { MediaTools.duration(format: format, video: selected.video) }

        init(_ data: Data, fromDisk: Bool) throws {
            let root = try MediaTools.json(data)
            if (root["packets"] as? [Fields] ?? []).contains(where: { packet in
                (packet["side_data_list"] as? [Fields] ?? []).contains { $0["side_data_type"] as? String == "Encryption info" }
            }) {
                throw MediaFailure(L10n.text("This video is copy-protected. Open it in the app where you purchased or downloaded it."))
            }
            self.data = data
            self.fromDisk = fromDisk
            streams = root["streams"] as? [Fields] ?? []
            format = root["format"] as? Fields ?? [:]
            selected = try MediaTools.primaryVideo(in: streams)
        }
    }

    private static func readHeader(_ url: URL, revision: String, cached: MediaProbeDiskCache.Probe? = nil) async throws -> Header {
        try Task.checkCancellation()
        if url.pathExtension.lowercased() == "iso" {
            throw MediaFailure(L10n.text("Open the ISO image in Finder and choose a video file inside."))
        }
        // A damaged or obsolete cached header is a miss. Only a fresh probe
        // can establish whether the video itself is unreadable.
        if case .header(let bytes) = cached, let header = try? Header(bytes, fromDisk: true) { return header }
        let data = try await activeHeaders.value(for: revision) {
            if let cached = await headerCache.read(revision) { return cached }
            let entries = "format=format_name,duration,start_time:format_tags=major_brand:stream=index,codec_name,codec_tag_string,codec_type,profile,level,has_b_frames,bits_per_raw_sample,width,height,sample_aspect_ratio,pix_fmt,color_primaries,color_transfer,color_space,color_range,duration,channels,field_order,avg_frame_rate,r_frame_rate,sample_rate:stream_tags=language,title,alpha_mode:stream_disposition=default,attached_pic,forced,hearing_impaired,comment:stream_side_data=\(sideFields)"
            // The MOV demuxer reports the underlying codec even for encrypted tracks.
            // Inspect only packet side data at the start; never scan the film for DRM.
            let checkEncryption = ["mp4", "m4v", "mov", "qt", "f4v", "3gp", "3gpp", "3g2", "3gpp2"].contains(url.pathExtension.lowercased())
            let packetLimit = checkEncryption ? ["-read_intervals", "%+#16"] : []
            let fields = checkEncryption ? entries + ":packet=:packet_side_data=side_data_type" : entries
            let args = ["-v", "error"] + inputFlags + packetLimit + ["-show_entries", fields, "-of", "json", url.path]
            let data = try await ToolCommand.run(executable("ffprobe"), args, timeout: 40)
            try Task.checkCancellation()
            try verifyRevision(revision, of: url)
            await headerCache.store(data, revision: revision)
            return data
        }
        return try Header(data, fromDisk: false)
    }

    private static func verifyRevision(_ revision: String, of url: URL) throws {
        guard try fileRevision(url) == revision else { throw MediaFailure(L10n.text("The file changed while it was being read. Open it again.")) }
    }

    private static func primaryVideo(in streams: [Fields]) throws -> (videos: [Fields], video: Fields, index: Int) {
        let videos = streams.filter { stream in
            stream["codec_type"] as? String == "video" && integer((stream["disposition"] as? Fields)?["attached_pic"]) != 1
        }
        guard let video = videos.first(where: { integer(($0["disposition"] as? Fields)?["default"]) == 1 }) ?? videos.first,
              let index = integer(video["index"]) else { throw MediaFailure(L10n.text("This file has no video track. Choose another file.")) }
        return (videos, video, index)
    }

    private static func duration(format: Fields, video: Fields) -> Double {
        // Elementary streams have no container timeline. FFmpeg can extrapolate a
        // four-second MPEG-1 clip to 15 ms from the VBR sentinel in its sequence header.
        if let demuxer = format["format_name"] as? String, ["mpegvideo", "m4v", "h264", "hevc", "vc1", "av1", "obu"].contains(demuxer) { return 0 }
        return number(format["duration"]) ?? number(video["duration"]) ?? 0
    }

    private static func bitsPerComponent(_ pixel: String) -> Int? {
        // Planar FFmpeg formats encode the component depth before the byte order.
        // Packed RGB names such as rgb48le encode the total instead.
        if ["rgb48le", "rgb48be", "bgr48le", "bgr48be", "rgba64le", "rgba64be", "bgra64le", "bgra64be"].contains(pixel) { return 16 }
        if pixel.hasSuffix("le") || pixel.hasSuffix("be") {
            let digits = pixel.dropLast(2).reversed().prefix(while: \.isNumber).reversed()
            if let value = Int(String(digits)), [9, 10, 12, 14, 16].contains(value) { return value }
        }
        if pixel.hasSuffix("p") && (pixel.hasPrefix("yuv") || pixel.hasPrefix("gbr")) { return 8 }
        if ["gray", "nv12", "nv21", "rgb24", "bgr24", "rgba", "bgra", "argb", "abgr", "yuyv422", "uyvy422"].contains(pixel) { return 8 }
        return nil
    }

    static func json(_ data: Data) throws -> Fields {
        let result: Any
        do { result = try JSONSerialization.jsonObject(with: data) }
        catch {
            RuntimeLog.shared.record("media.metadata.decode", code: (error as NSError).code)
            log.error("Could not decode media metadata: \(error.localizedDescription, privacy: .private)")
            throw MediaFailure(L10n.text("Could not read the file details."))
        }
        guard let fields = result as? Fields else { throw MediaFailure(L10n.text("Could not read the file details.")) }
        return fields
    }

    private static func integer(_ value: Any?) -> Int? {
        if let value = value as? NSNumber { return value.intValue }
        return (value as? String).flatMap(Int.init)
    }

    private static func number(_ value: Any?) -> Double? {
        let value = (value as? String).flatMap(Double.init) ?? (value as? NSNumber)?.doubleValue
        return value.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    private static func frameRate(_ value: Any?) -> Double? {
        guard let text = value as? String else { return nil }
        let parts = text.split(separator: "/")
        guard parts.count == 2, let numerator = Double(parts[0]), let denominator = Double(parts[1]),
              numerator.isFinite, numerator > 0, denominator.isFinite, denominator > 0 else { return nil }
        return numerator / denominator
    }

    private static func tracks(_ streams: [Fields], kind: String) -> [MediaTrack] {
        streams.compactMap { stream in
            guard stream["codec_type"] as? String == kind, let index = integer(stream["index"]) else { return nil }
            let tags = stream["tags"] as? Fields ?? [:]
            let disposition = stream["disposition"] as? Fields
            return MediaTrack(index: index, codec: stream["codec_name"] as? String ?? "",
                              language: tags["language"] as? String ?? "und", title: tags["title"] as? String ?? "",
                              isDefault: integer(disposition?["default"]) == 1, channels: integer(stream["channels"]),
                              subtitleRoles: kind == "subtitle" ? SubtitleRole.allCases.filter { integer(disposition?[$0.rawValue]) == 1 } : nil,
                              audioProfile: kind == "audio" ? stream["profile"] as? String : nil, sampleRate: integer(stream["sample_rate"]))
        }
    }

    static func baseLayerName(_ compatibilityID: Int?) -> String? {
        switch compatibilityID {
        case 1, 6: return "HDR10"
        case 2: return "SDR"
        case 4: return "HLG"
        default: return nil
        }
    }

    // Use container configuration and independently detected frame SEI. Dolby Vision
    // and ST 2094-40 are not mutually exclusive in hybrid sources.
    static func classifyHDR(_ entries: [[String: Any]], transfer: String, primaries: String, dvTag: Bool = false)
        -> (name: String, statics: [String], dolby: Bool, config: [String: String], dynamic: Bool) {
        var statics = Set<String>()
        var config = [String: String]()
        var dynamic = false
        var dolby = dvTag
        for entry in entries {
            let type = (entry["side_data_type"] as? String ?? "").lowercased()
            if type.contains("dovi") || type.contains("dolby vision") { dolby = true }
            if type.contains("dovi configuration") {
                for key in dvKeys {
                    if let number = entry[key] as? NSNumber { config[key] = number.stringValue }
                    else if let text = entry[key] as? String { config[key] = text }
                }
            }
            if type.contains("smpte2094-40") || type.contains("smpte 2094-40") || type.contains("hdr10+") {
                dynamic = true
            }
            if type.contains("mastering display") || type.contains("content light") {
                statics.insert(entry.keys.sorted().map { "\($0)=\(entry[$0] ?? "")" }.joined(separator: "|"))
            }
        }
        let name = hdrName(dolby: dolby, config: config, dynamic: dynamic, transfer: transfer, primaries: primaries)
        return (name, statics.sorted(), dolby, config, dynamic)
    }

    static func hdrName(dolby: Bool, config: [String: String], dynamic: Bool, transfer: String, primaries: String) -> String {
        if dolby {
            let profile = config["dv_profile"].map { " P\($0)" } ?? ""
            let additional = dynamic ? " + HDR10+" : ""
            let title = "Dolby Vision" + profile + additional
            guard let base = baseLayerName(config["dv_bl_signal_compatibility_id"].flatMap(Int.init)) else { return title }
            return L10n.text("\(title) · \(base) base layer")
        }
        if dynamic { return "HDR10+" }
        if transfer == "arib-std-b67" { return "HLG" }
        if transfer == "smpte2084" { return primaries == "bt2020" ? "HDR10 (PQ)" : "HDR (PQ)" }
        if transfer.isEmpty || transfer == "unknown" || transfer == "reserved" { return L10n.text("HDR unspecified") }
        if transfer == "bt709" && primaries == "bt709" { return "SDR (BT.709)" }
        return "SDR"
    }

    private static func containerInfo(_ raw: String, ext: String, brand: String?) -> (name: String, mime: String) {
        let formats = Set(raw.split(separator: ",").map(String.init))
        if formats.contains("matroska") { return ext == "webm" ? ("WebM", "video/webm") : ("MKV", "video/x-matroska") }
        if formats.contains("mov") {
            // FFprobe uses the same demuxer name for all ISO Base Media formats.
            // Trust the file's brand first; older QuickTime files can lack an ftyp box.
            let brand = brand?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            if brand.hasPrefix("3g2") || (brand.isEmpty && ["3g2", "3gpp2"].contains(ext)) { return ("3G2", "video/3gpp2") }
            if brand.hasPrefix("3g") || (brand.isEmpty && ["3gp", "3gpp"].contains(ext)) { return ("3GP", "video/3gpp") }
            if brand == "qt" || (brand.isEmpty && ["mov", "qt"].contains(ext)) { return ("MOV", "video/quicktime") }
            return ("MP4", "video/mp4")
        }
        if formats.contains("avi") { return ("AVI", "video/x-msvideo") }
        if formats.contains("mpegts") || formats.contains("mpegtsraw") { return ("MPEG-TS", "video/mp2t") }
        if formats.contains("mpeg") || formats.contains("mpegvideo") { return ("MPEG", "video/mpeg") }
        if formats.contains("asf") { return ("ASF", ext == "wmv" ? "video/x-ms-wmv" : "video/x-ms-asf") }
        if formats.contains("flv") { return ("FLV", "video/x-flv") }
        if formats.contains("ogg") { return ("Ogg", "video/ogg") }
        if formats.contains("mxf") { return ("MXF", "application/mxf") }
        if formats.contains("rm") { return ("RM", "application/vnd.rn-realmedia") }
        if formats.contains("dv") { return ("DV", "video/dv") }
        if formats.contains("ivf") { return ("IVF", "video/x-ivf") }
        if formats.contains("m4v") { return ("MPEG-4", "video/mp4v-es") }
        if formats.contains("hevc") { return ("HEVC", "video/h265") }
        if formats.contains("h264") { return ("H.264", "video/h264") }
        return (ext.isEmpty ? raw : ext.uppercased(), "application/octet-stream")
    }
}
