import Foundation

enum SubtitleRole: String, Codable, CaseIterable, Sendable {
    case forced, hearingImpaired = "hearing_impaired", commentary = "comment"
}

struct MediaTrack: Hashable, Codable, Identifiable, Sendable {
    let index: Int
    let codec: String
    let language: String
    let title: String
    let isDefault: Bool
    let channels: Int?
    // Older cached subtitle tracks did not record dispositions.
    var subtitleRoles: [SubtitleRole]?
    var audioProfile: String?
    var sampleRate: Int?
    var id: Int { index }
    var canCopyAudioToMP4: Bool { ["aac", "ac3", "eac3", "mp3", "alac"].contains(codec) }
    var needsSamsungAudioConversion: Bool {
        switch codec {
        case "dts", "truehd", "amr_nb", "amr_wb", "qcelp", "wmav1": return true
        default: return false
        }
    }
    var label: String {
        let locale = InterfaceLanguage.active.locale
        let name = language == "und" || language.isEmpty ? "" :
            (locale.localizedString(forLanguageCode: language)?.capitalized(with: locale) ?? language.uppercased())
        return [name, title, codec.uppercased(), L10n.text("No. \(index)")].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

struct MediaInfo: Hashable, Codable, Sendable {
    let duration: Double
    let timelineStart: Double
    let videoCodec: String
    let videoProfile: String?
    let videoLevel: Int?
    let bitDepth: Int?
    let container: String
    let width: Int
    let height: Int
    let sampleAspectRatio: String?
    let audioTracks: [MediaTrack]
    let subtitleTracks: [MediaTrack]
    let videoIndex: Int
    let pixelFormat: String
    let colorPrimaries: String
    let transfer: String
    let colorMatrix: String
    let colorRange: String
    let hdrMetadata: [String]
    let dolbyVision: Bool
    let dolbyConfiguration: [String: String]
    let videoStreamCount: Int
    let hasBFrames: Bool?
    let videoTag: String
    var dolbyVisionProfile: Int? { dolbyConfiguration["dv_profile"].flatMap(Int.init) }
    var dolbyBase: Int? { dolbyConfiguration["dv_bl_signal_compatibility_id"].flatMap(Int.init) }
    // Keep probe cache entries independent of the interface language.
    var hdr: String {
        MediaTools.hdrName(dolby: dolbyVision, config: dolbyConfiguration, dynamic: dynamicHDR10Plus,
                           transfer: transfer, primaries: colorPrimaries)
    }

    var samsungVideoMode: String {
        guard dolbyVision else { return hdr }
        guard let base = MediaTools.baseLayerName(dolbyBase) else { return L10n.text("No compatible Dolby Vision base layer") }
        let mode = dynamicHDR10Plus && base == "HDR10" ? "HDR10+" : base
        return L10n.text("\(mode) from Dolby Vision")
    }
    let dynamicHDR10Plus: Bool
    let mimeType: String
    // An older probe cache has no value for this property and will be probed again.
    var hasComplexPresentation = false
    var compatibilityFrameRate: Double?

    var videoCodecName: String {
        switch videoCodec {
        case "h264": return "H.264"
        case "hevc": return "HEVC (H.265)"
        case "mpeg4": return "MPEG-4"
        case "mpeg2video": return "MPEG-2"
        case "mpeg1video": return "MPEG-1"
        case "prores": return "ProRes"
        case "dnxhd": return "DNxHD"
        case "vc1": return "VC-1"
        case "": return L10n.text("Unknown codec")
        default: return videoCodec.uppercased()
        }
    }

    var videoDescription: String {
        var parts = [videoCodecName]
        if let videoProfile { parts.append(videoProfile) }
        if let level = videoLevel {
            if videoCodec == "h264" {
                parts.append(level == 9 ? "L1b" : "L\(level / 10).\(level % 10)")
            } else if videoCodec == "hevc" {
                parts.append("L\(level / 30).\((level % 30) / 3)")
            }
        }
        if let bitDepth { parts.append(L10n.text("\(bitDepth)-bit")) }
        return parts.joined(separator: " · ")
    }

    var samsungVideoLimitation: String? {
        let profile = videoProfile?.lowercased() ?? ""
        if videoCodec == "h264" && ((bitDepth ?? 0) > 8 || profile.contains("4:2:2") || profile.contains("4:4:4")) {
            return L10n.text("Samsung S92C supports the 8-bit H.264 Baseline, Main, and High profiles.")
        }
        if videoCodec == "hevc" && ((bitDepth ?? 0) > 10 || pixelFormat.hasPrefix("yuv422") || pixelFormat.hasPrefix("yuv444")) {
            return L10n.text("HEVC on Samsung S92C requires Main or Main 10 with 4:2:0 color.")
        }
        if ["prores", "ffv1", "dnxhd"].contains(videoCodec) {
            return L10n.text("Samsung S92C does not support \(videoCodecName) video.")
        }
        return nil
    }

    var summary: String {
        [container.uppercased(), videoCodecName, "\(width)×\(height)", hdr].joined(separator: " · ")
    }

    func effectiveAudio(_ index: Int?) -> MediaTrack? {
        if let index { return audioTracks.first { $0.index == index } }
        return audioTracks.first(where: \.isDefault) ?? audioTracks.first
    }

    func audioForPreparation(_ selected: Int?) throws -> [MediaTrack] {
        guard let selected else { return audioTracks }
        guard let track = effectiveAudio(selected) else { throw MediaFailure(L10n.text("This audio track is unavailable. Choose another.")) }
        return [track]
    }

    var canCopyVideoToMP4: Bool { ["h264", "hevc", "mpeg4", "av1"].contains(videoCodec) }

    func canCopyToMP4(audioIndex: Int?) -> Bool {
        guard let audio = try? audioForPreparation(audioIndex) else { return false }
        return canCopyVideoToMP4 && audio.allSatisfy(\.canCopyAudioToMP4)
    }

    var isLegacyMPEG4AVI: Bool {
        container == "AVI" && videoCodec == "mpeg4" && ["XVID", "DX50", "DIVX"].contains(videoTag.uppercased())
    }

    func prefersS92CMP4(audioIndex: Int? = nil) -> Bool {
        isLegacyMPEG4AVI && canCopyToMP4(audioIndex: audioIndex)
    }

    /// Preserve the effective soundtrack, including the file's default dub in automatic mode.
    func samsungAudioConversionIndex(audioIndex: Int?) -> Int? {
        guard let track = effectiveAudio(audioIndex), track.needsSamsungAudioConversion,
              samsungVideoLimitation == nil || supportsSamsungCompatibilityCopy,
              !dolbyVision || MediaTools.baseLayerName(dolbyBase) != nil else { return nil }
        return track.index
    }

    /// These checks apply to the owner's 2023 Samsung, not to every UPnP renderer.
    func samsungCompatibilityIssue(audioIndex: Int? = nil) -> String? {
        if dolbyVision && MediaTools.baseLayerName(dolbyBase) == nil {
            return L10n.text("This Dolby Vision file has no HDR10, HLG, or SDR base layer compatible with Samsung S92C. Choose another file or a TV with Dolby Vision.")
        }
        if effectiveAudio(audioIndex)?.needsSamsungAudioConversion == true && !supportsSamsungCompatibilityCopy {
            return samsungVideoLimitation
        }
        return nil
    }
}

struct PreparedMedia: Sendable {
    var url: URL
    let mimeType: String
    let isRemuxed: Bool
    let subtitleNotice: String?
    let mediaInfo: MediaInfo
    var duration: Double { mediaInfo.duration }
    let scratchDirectory: URL?
    // A track-only remux may leave the original container in place.
    var allowsContainerRetry = true

    func cleanup() {
        if let scratchDirectory { try? FileManager.default.removeItem(at: scratchDirectory) }
    }
}

struct ContainerCopyUnavailable: LocalizedError {
    var errorDescription: String? { L10n.text("Could not move the tracks to another container.") }
}

struct MediaFailure: LocalizedError {
    let errorDescription: String?
    let canRetryWithSoftwareEncoder: Bool

    init(_ message: String, canRetryWithSoftwareEncoder: Bool = false) {
        errorDescription = message
        self.canRetryWithSoftwareEncoder = canRetryWithSoftwareEncoder
    }
}
