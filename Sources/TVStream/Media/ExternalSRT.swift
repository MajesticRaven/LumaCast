import Foundation

/// Snapshot the entire sidecar before FFmpeg starts working on the movie.
struct ExternalSRT {
    private let directory: URL
    private let sourceTitle: String
    private var inputURL: URL { directory.appendingPathComponent("captions.srt") }

    init?(_ selected: URL?, duration: Double? = nil) async throws {
        guard let selected else { return nil }
        guard selected.isFileURL, selected.pathExtension.lowercased() == "srt",
              (try? selected.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw MediaFailure(L10n.text("The subtitle file is unavailable. Choose the SRT file again or turn off subtitles."))
        }
        try Task.checkCancellation()
        let (text, cues) = try Self.captions(in: Self.readText(selected), duration: duration)
        // A valid sidecar can belong entirely after the end of a shorter cut.
        guard cues > 0 else { return nil }
        sourceTitle = selected.deletingPathExtension().lastPathComponent
        directory = try RemuxWorkspace.directory()
        do {
            try Data(text.utf8).write(to: inputURL)
            let probe = try MediaTools.executable("ffprobe")
            let data = try await ToolCommand.run(probe, ["-v", "error", "-select_streams", "s:0", "-count_packets",
                "-show_entries", "stream=nb_read_packets", "-of", "csv=p=0"] + inputArguments, timeout: 20)
            let count = Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            guard count == cues else { throw Self.invalidTiming }
        } catch {
            cleanup()
            throw error
        }
    }

    private static var invalidTiming: MediaFailure {
        MediaFailure(L10n.text("Could not read all SRT cues. Check the subtitle timing and text."))
    }

    private static func readText(_ url: URL) throws -> String {
        // Bound the in-memory conversion even if a large movie is renamed to .srt.
        let limit = 32 * 1_024 * 1_024
        guard let file = try? FileHandle(forReadingFrom: url) else {
            throw MediaFailure(L10n.text("Could not open the subtitle file. Choose the SRT file again."))
        }
        defer { try? file.close() }
        let size = try file.seekToEnd()
        guard size <= limit else { throw MediaFailure(L10n.text("The subtitle file exceeds 32 MB. Check that you selected an SRT file.")) }
        try file.seek(toOffset: 0)
        let data = try file.read(upToCount: Int(size) + 1) ?? Data()
        guard data.count == Int(size) else { throw MediaFailure(L10n.text("The subtitle file changed. Choose it again.")) }
        let text: String?
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            text = String(data: data.dropFirst(3), encoding: .utf8)
        } else if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            text = String(data: data, encoding: .utf16)
        } else if data.count >= 4 && data[1] == 0 && data[3] == 0 {
            text = String(data: data, encoding: .utf16LittleEndian)
        } else if data.count >= 4 && data[0] == 0 && data[2] == 0 {
            text = String(data: data, encoding: .utf16BigEndian)
        } else if let utf8 = String(data: data, encoding: .utf8) {
            text = utf8
        } else {
            // Almost every byte is valid in Windows-1251. Blindly falling back to
            // it would turn other legacy alphabets or damaged UTF-8 into Cyrillic.
            var converted: NSString?
            var lossy: ObjCBool = false
            let encoding = NSString.stringEncoding(for: data, encodingOptions: nil, convertedString: &converted,
                                                   usedLossyConversion: &lossy)
            text = encoding == String.Encoding.windowsCP1251.rawValue && !lossy.boolValue ? converted as String? : nil
        }
        guard let text, !text.unicodeScalars.contains(where: { scalar in
            let value = scalar.value
            return (value < 32 && value != 9 && value != 10 && value != 13) ||
                   (127...159).contains(value) || value == 0xFFFD
        }) else { throw MediaFailure(L10n.text("Could not determine the subtitle encoding. Save the SRT file in UTF-8 and choose it again.")) }
        return text.utf8.contains(13)
            ? text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") : text
    }

    private static func time(_ value: Substring?) -> Double? {
        guard let value else { return nil }
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, let hours = UInt(parts[0]), let minutes = UInt(parts[1]), minutes < 60,
              let seconds = Double(parts[2].replacingOccurrences(of: ",", with: ".")), (0..<60).contains(seconds) else { return nil }
        return Double(hours) * 3600 + Double(minutes) * 60 + seconds
    }

    private static func captions(in text: String, duration: Double?) throws -> (String, Int) {
        // Match what the user supplied against every packet the SRT demuxer
        // found. Otherwise malformed cues later in a valid-looking file vanish.
        enum LineState { case boundary, index, timing, text }
        var state = LineState.boundary
        var foundCue = false
        var kept = 0
        var keepText = false
        var output = ""
        let endMS = duration.flatMap { seconds -> Int64? in
            guard seconds > 0, seconds * 1_000 < Double(Int64.max) else { return nil }
            return Int64(seconds * 1_000)
        }
        var malformed = false
        text.enumerateLines { line, stop in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                malformed = state == .index || state == .timing
                state = .boundary
            } else if state == .boundary || state == .index,
                      trimmed.first?.isNumber == true && trimmed.drop(while: { $0.isNumber }).first == ":",
                      let arrow = trimmed.range(of: "-->") {
                let from = trimmed[..<arrow.lowerBound].split(whereSeparator: \.isWhitespace).first
                let right = trimmed[arrow.upperBound...].drop(while: \.isWhitespace)
                let to = right.prefix(while: { !$0.isWhitespace })
                guard let start = time(from), let end = time(to), end >= start else {
                    malformed = true
                    stop = true
                    return
                }
                foundCue = true
                keepText = endMS.map { start < Double($0) / 1_000 } ?? true
                if keepText {
                    kept += 1
                    if kept > 1 { output += "\n" }
                    output += "\(kept)\n"
                    if let endMS, end > Double(endMS) / 1_000 {
                        let stamp = String(format: "%02lld:%02lld:%02lld,%03lld",
                                           endMS / 3_600_000, endMS / 60_000 % 60, endMS / 1_000 % 60, endMS % 1_000)
                        output += trimmed[..<to.startIndex] + stamp + trimmed[to.endIndex...]
                    } else {
                        output += trimmed
                    }
                    output += "\n"
                }
                state = .timing
            } else if state == .boundary {
                malformed = !trimmed.utf8.allSatisfy { (48...57).contains($0) }
                state = .index
            } else if state == .index {
                malformed = true
            } else {
                state = .text
                if keepText { output += line + "\n" }
            }
            stop = malformed
        }
        guard !malformed, foundCue, state == .boundary || state == .text else { throw invalidTiming }
        return (output, kept)
    }

    var inputArguments: [String] { ["-protocol_whitelist", "file", "-f", "srt", "-i", inputURL.path] }

    func outputArguments(mp4: Bool, embeddedCount: Int) -> [String] {
        var args = ["-c:s:0", mp4 ? "mov_text" : "srt", "-metadata:s:s:0", "title=" + sourceTitle, "-disposition:s:0", "default"]
        for index in 0..<embeddedCount { args += ["-disposition:s:\(index + 1)", "-default"] }
        return args
    }

    func cleanup() { try? FileManager.default.removeItem(at: directory) }
}


extension MediaTools {
    static func validateExternalSubtitle(_ url: URL) async throws {
        let validated = try await ExternalSRT(url)
        validated?.cleanup()
    }
}
