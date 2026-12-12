import Foundation

private enum HTTPByteSelection: Equatable {
    case whole, slice(Int64, Int64), unsatisfiable

    static func resolve(_ value: String?, length: Int64) -> Self {
        guard let value, let equals = value.firstIndex(of: "=") else { return .whole }
        let unit = value[..<equals].trimmingCharacters(in: .whitespaces)
        guard unit.lowercased() == "bytes" else { return .whole }
        let spec = value[value.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        // A server may answer requests for multiple ranges with the full representation.
        guard !spec.contains(",") else { return .whole }
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, length > 0 else { return .unsatisfiable }
        func number(_ digits: Substring) -> Int64? {
            guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            // Very large decimal suffixes/end offsets include the rest of the representation.
            let trimmed = digits.drop(while: { $0 == "0" })
            return trimmed.isEmpty ? 0 : (Int64(trimmed) ?? .max)
        }
        if parts[0].isEmpty {
            guard let size = number(parts[1]), size > 0 else { return .unsatisfiable }
            return .slice(length - min(length, size), length - 1)
        }
        guard let start = number(parts[0]), start < length else { return .unsatisfiable }
        if parts[1].isEmpty { return .slice(start, length - 1) }
        guard let end = number(parts[1]), end >= start else { return .unsatisfiable }
        return .slice(start, min(end, length - 1))
    }
}

struct HTTPMediaResponse {
    let status: String
    let fields: [String]
    var start: Int64 = 0
    var bodyLength: Int64 = 0
    var permitsConnectionReuse = false
    var requestedTime: MediaTimeRange?
    var timeRequest: (fromBeginning: Bool, includesBytes: Bool)?

    private static func empty(_ status: String, extra: [String] = []) -> Self {
        Self(status: status, fields: extra + ["Content-Length: 0"])
    }

    static func plan(for movie: PublishedMovie, header: String, timed: TransportSlice? = nil) -> Self {
        let features = "DLNA.ORG_OP=" + (movie.supportsTimeSeek ? "11" : "01") + ";DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"
        let lines = header.components(separatedBy: "\r\n")
        let request = (lines.first ?? "").split(separator: " ")
        guard request.count == 3, ["HTTP/1.0", "HTTP/1.1"].contains(request[2]) else {
            return empty("400 Bad Request")
        }
        let method = request[0]
        guard method == "GET" || method == "HEAD" else {
            return empty("405 Method Not Allowed", extra: ["Allow: GET, HEAD"])
        }
        guard request[1].prefix(while: { $0 != "?" }) == movie.path else {
            return empty("404 Not Found")
        }
        var fields: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return empty("400 Bad Request") }
            let key = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let existing = fields[key] { fields[key] = existing + "," + value }
            else { fields[key] = value }
        }
        if let match = fields["if-none-match"] {
            let validators = match.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            if validators.contains(movie.etag) || validators.contains("W/" + movie.etag) || validators.contains("*") {
                return Self(status: "304 Not Modified", fields: ["ETag: \(movie.etag)"])
            }
        }
        let rangeValid = fields["if-range"] == nil || fields["if-range"] == movie.etag
        // DLNA renderers probe a stored file with HEAD and Range: bytes=0- to learn its full length.
        var selection = HTTPByteSelection.resolve(rangeValid ? fields["range"] : nil, length: movie.length)
        let speed = fields["playspeed.dlna.org"]
        let requestsTrickMode = speed != nil && speed != "1" && speed != "1/1"
        let timeRange = fields["timeseekrange.dlna.org"]
        // A renderer may check the duration with HEAD npt=0-, then GET npt=0-
        // to start playback. Both refer to byte zero even without a time index.
        let fromBeginning = timeRange?.range(of: #"^npt=(?:0+|0+:00:00)(?:\.0+)?-$"#,
                                              options: [.regularExpression, .caseInsensitive]) != nil
        let diagnostic = timeRange.map { _ in (fromBeginning: fromBeginning, includesBytes: fields["range"] != nil) }
        var selectedTime: TransportSlice?
        if requestsTrickMode || (selection == .whole && timeRange != nil && !fromBeginning) {
            var refused = empty("406 Not Acceptable", extra: ["Accept-Ranges: bytes", "contentFeatures.dlna.org: \(features)"])
            refused.timeRequest = diagnostic
            guard !requestsTrickMode, let layout = movie.transportLayout, fields["range"] == nil, let timeRange,
                  let ms = movie.durationMilliseconds else { return refused }
            let duration = Double(ms) / 1000
            guard let range = MediaTimeRange(timeRange, duration: duration) else { return refused }
            guard let timed else { refused.requestedTime = range; return refused }
            guard !timed.bytes.isEmpty, timed.bytes.lowerBound >= 0, timed.bytes.upperBound <= movie.length,
                  timed.bytes.lowerBound.isMultiple(of: Int64(layout.rawValue)), timed.bytes.upperBound.isMultiple(of: Int64(layout.rawValue)),
                  timed.start >= 0, timed.start <= range.start, timed.end >= (range.end ?? duration),
                  timed.start < timed.end, timed.end <= duration else { return refused }
            selection = .slice(timed.bytes.lowerBound, timed.bytes.upperBound - 1)
            selectedTime = timed
        }
        var fieldsOut = ["Content-Type: \(movie.mime)", "Accept-Ranges: bytes", "ETag: \(movie.etag)",
                         "contentFeatures.dlna.org: \(features)"]
        let modes = ["streaming": "Streaming", "interactive": "Interactive", "background": "Background"]
        fieldsOut.append("transferMode.dlna.org: " + (modes[fields["transfermode.dlna.org"]?.lowercased() ?? ""] ?? "Streaming"))
        if fields["getmediainfo.sec"] != nil, let duration = movie.durationMilliseconds {
            fieldsOut.append("MediaInfo.sec: SEC_Duration=\(duration);")
        }
        let status: String, start: Int64, count: Int64
        switch selection {
        case .whole:
            status = "200 OK"; start = 0; count = movie.length
        case let .slice(first, last):
            status = "206 Partial Content"; start = first; count = last - first + 1
            fieldsOut.append("Content-Range: bytes \(first)-\(last)/\(movie.length)")
        case .unsatisfiable:
            return empty("416 Range Not Satisfiable", extra: ["Accept-Ranges: bytes", "Content-Range: bytes */\(movie.length)"])
        }
        if let timed = selectedTime, let ms = movie.durationMilliseconds {
            let npt = String(format: "npt=%.3f-%.3f/%.3f", locale: Locale(identifier: "en_US_POSIX"),
                             timed.start, timed.end, Double(ms) / 1000)
            fieldsOut.append("TimeSeekRange.dlna.org: " + npt)
        } else if fromBeginning && start == 0 && count == movie.length {
            if let ms = movie.durationMilliseconds {
                let end = String(format: "%lld:%02lld:%02lld.%03lld", ms / 3_600_000,
                             ms / 60_000 % 60, ms / 1_000 % 60, ms % 1_000)
                fieldsOut.append("TimeSeekRange.dlna.org: npt=0:00:00.000-\(end)/\(end)")
            } else {
                fieldsOut.append("TimeSeekRange.dlna.org: npt=0:00:00.000-/*")
            }
        }
        fieldsOut.append("Content-Length: \(count)")
        let connectionTokens = (fields["connection"] ?? "").lowercased().split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        // A request body would need draining before parsing the next request.
        // We only serve GET/HEAD, so finish the response and close in that case.
        let noRequestBody = fields["transfer-encoding"] == nil && (fields["content-length"] ?? "0") == "0"
        let persistent = noRequestBody && !connectionTokens.contains("close") &&
            (request[2] == "HTTP/1.1" || connectionTokens.contains("keep-alive"))
        return Self(status: status, fields: fieldsOut, start: start, bodyLength: method == "HEAD" ? 0 : count,
                    permitsConnectionReuse: persistent, timeRequest: diagnostic)
    }
}
