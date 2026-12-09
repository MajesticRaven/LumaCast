import Foundation

/// Plan the same caption streams, dispositions and fonts for remuxing and encoding.
struct PreparedSubtitles {
    let tracks: [MediaTrack]
    let external: ExternalSRT?
    let explicitSelection: Bool

    init(info: MediaInfo, enabled: Bool, selected: Int?, externalURL: URL?) async throws {
        explicitSelection = enabled && selected != nil
        if enabled, let selected {
            guard let track = info.subtitleTracks.first(where: { $0.index == selected }) else {
                throw MediaFailure(L10n.text("The subtitle track is unavailable. Choose another in the video settings."))
            }
            tracks = [track]
            self.external = nil
        } else if enabled, let externalURL {
            external = try await ExternalSRT(externalURL, duration: info.duration)
            // When every external cue falls outside this movie, an embedded
            // default or forced track would display a different subtitle choice.
            tracks = external == nil ? [] : info.subtitleTracks
        } else {
            tracks = enabled ? info.subtitleTracks : []
            external = nil
        }
    }

    func requiresRemux(of info: MediaInfo) -> Bool {
        explicitSelection && (info.subtitleTracks.count != 1 || tracks.first?.isDefault != true)
    }

    var allowsMP4: Bool {
        // The MP4 muxer marks its first subtitle as default if none was selected.
        let hasDefault = explicitSelection || tracks.isEmpty || external != nil || tracks.contains(where: \.isDefault)
        return hasDefault && tracks.allSatisfy { outputCodec($0, mp4: true) != nil }
    }

    private func outputCodec(_ track: MediaTrack, mp4: Bool) -> String? {
        if mp4 {
            return ["mov_text", "subrip", "text"].contains(track.codec) ? "mov_text" : nil
        }
        switch track.codec {
        case "mov_text", "text": return "subrip"
        case "subrip", "ass", "ssa", "webvtt", "hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle": return track.codec
        default: return nil
        }
    }

    func validateSelection(mp4: Bool) throws {
        if explicitSelection, let track = tracks.first, outputCodec(track, mp4: mp4) == nil {
            throw MediaFailure(L10n.text("Could not send the selected \(track.codec.uppercased()) subtitles. Choose another track or an SRT file."))
        }
    }

    private func shouldBeDefault(_ track: MediaTrack) -> Bool {
        external == nil && (explicitSelection || track.isDefault)
    }

    private func outputLanguage(_ track: MediaTrack, mp4: Bool) -> String {
        guard mp4 else { return track.language }
        return Locale.Language(identifier: track.language).languageCode?.identifier(.alpha3) ?? track.language
    }

    func mappingArguments(mp4: Bool, source: Int = 0, externalInput: Int = 1) -> [String] {
        var arguments = external == nil ? [] : ["-map", "\(externalInput):s:0"]
        for track in tracks where outputCodec(track, mp4: mp4) != nil { arguments += ["-map", "\(source):\(track.index)"] }
        // Matroska attachments contain the original typefaces referenced by styled subtitles.
        if !mp4 && tracks.contains(where: { $0.codec == "ass" || $0.codec == "ssa" }) { arguments += ["-map", "\(source):t?"] }
        return arguments
    }

    func outputArguments(mp4: Bool) -> [String] {
        let embedded = tracks.filter { outputCodec($0, mp4: mp4) != nil }
        var arguments = external?.outputArguments(mp4: mp4, embeddedCount: embedded.count) ?? []
        for (index, track) in embedded.enumerated() {
            let output = "s:\(index + (external == nil ? 0 : 1))"
            if let codec = outputCodec(track, mp4: mp4), codec != track.codec { arguments += ["-c:" + output, codec] }
            let language = outputLanguage(track, mp4: mp4)
            if language != track.language { arguments += ["-metadata:s:" + output, "language=" + language] }
            if external == nil { arguments += ["-disposition:" + output, shouldBeDefault(track) ? "+default" : "-default"] }
        }
        return arguments
    }

    func matches(_ output: [MediaTrack], mp4: Bool) -> Bool {
        var result = output[...]
        if external != nil {
            guard let first = result.popFirst(), first.codec == (mp4 ? "mov_text" : "subrip"), first.isDefault else { return false }
        }
        for track in tracks where outputCodec(track, mp4: mp4) != nil {
            guard let actual = result.popFirst(), actual.codec == outputCodec(track, mp4: mp4), actual.language == outputLanguage(track, mp4: mp4),
                  actual.isDefault == shouldBeDefault(track) else { return false }
        }
        return result.isEmpty
    }

    func notice(mp4: Bool) -> String? {
        let skipped = tracks.filter { outputCodec($0, mp4: mp4) == nil }
        guard !skipped.isEmpty else { return nil }
        let labels = skipped.map(\.label).joined(separator: ", ")
        return L10n.text("Skipped subtitles while preparing the video — \(labels)")
    }
}
