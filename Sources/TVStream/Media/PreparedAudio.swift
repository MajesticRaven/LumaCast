import Foundation

extension MediaTrack {
    var samsungOutputChannels: Int { min(6, max(1, channels ?? 2)) }
    var samsungOutputCodec: String { samsungOutputChannels == 6 ? "ac3" : "aac" }

    func samsungAACEncoderArguments(outputIndex: Int) -> [String] {
        let stream = "a:\(outputIndex)"
        return ["-c:\(stream)", "aac", "-profile:\(stream)", "aac_low", "-aac_coder:\(stream)", "fast", "-ar:\(stream)", "48000",
                "-ac:\(stream)", String(samsungOutputChannels), "-b:\(stream)", String(samsungOutputChannels * 96_000)]
    }
}

/// Maps the requested tracks and validates their codecs, channels and default selection.
struct PreparedAudio {
    let tracks: [MediaTrack]
    let selected: Int?
    private let convertedTrack: MediaTrack?

    init(_ info: MediaInfo, selected: Int?, convertForSamsung: Bool) throws {
        tracks = try info.audioForPreparation(selected)
        self.selected = selected
        if convertForSamsung {
            guard selected != nil, tracks.count == 1, let track = tracks.first, track.needsSamsungAudioConversion else {
                throw MediaFailure(L10n.text("Could not select an audio track to prepare."))
            }
            convertedTrack = track
        } else {
            convertedTrack = nil
        }
    }

    var fitsMP4: Bool { convertedTrack != nil || tracks.allSatisfy(\.canCopyAudioToMP4) }

    var encoderArguments: [String] {
        guard let convertedTrack else { return ["-c:a", "copy"] }
        if convertedTrack.samsungOutputCodec == "ac3" {
            return ["-c:a:0", "ac3", "-ar:a:0", "48000", "-ac:a:0", "6", "-b:a:0", "640000"]
        }
        return convertedTrack.samsungAACEncoderArguments(outputIndex: 0)
    }

    func matches(_ output: [MediaTrack]) -> Bool {
        guard MediaTools.matchesAudioSelection(tracks, output: output, selected: selected) else { return false }
        if let convertedTrack {
            guard let track = output.first else { return false }
            return track.codec == convertedTrack.samsungOutputCodec && track.channels == convertedTrack.samsungOutputChannels
                && track.language == convertedTrack.language
        }
        return tracks.map(\.codec) == output.map(\.codec) && tracks.map(\.channels) == output.map(\.channels)
    }
}
