import Foundation

// This slower path runs only if ordinary Codable decoding rejected the manifest.
extension LibraryState {
    static func recovering(_ data: Data, using backup: LibraryState?) -> LibraryState? {
        typealias Object = [String: Any]
        guard var root = (try? JSONSerialization.jsonObject(with: data)) as? Object,
              (root["formatVersion"] as? Int ?? 1) <= 1,
              root["items"] is [Any] || root["folders"] is [Any] else { return nil }
        let decoder = JSONDecoder()
        func serialized(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        let fallback = backup.flatMap { try? JSONEncoder().encode($0) }
            .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? Object } ?? [:]

        // Replace only the field that failed decoding. Missing optional fields regain
        // their schema defaults; required fields such as a bad timestamp use a safe value.
        func repaired<T: Decodable>(_ object: Object, defaults: Object, as type: T.Type) -> Object? {
            var value = object
            var changed = Set<String>()
            while true {
                do {
                    _ = try decoder.decode(type, from: serialized(value))
                    return value
                } catch {
                    let key: String?
                    switch error {
                    case let DecodingError.keyNotFound(missing, context):
                        key = context.codingPath.first?.stringValue ?? missing.stringValue
                    case let DecodingError.typeMismatch(_, context), let DecodingError.valueNotFound(_, context),
                         let DecodingError.dataCorrupted(context):
                        key = context.codingPath.first?.stringValue
                    default: return nil
                    }
                    guard let key, changed.insert(key).inserted else { return nil }
                    value[key] = defaults[key]
                }
            }
        }
        func records<T: Decodable>(_ key: String, defaults: Object, as type: T.Type) -> [Object] {
            let old = fallback[key] as? [Object] ?? []
            let oldByID = Dictionary(old.compactMap { row in (row["id"] as? String).map { ($0, row) } },
                                     uniquingKeysWith: { first, _ in first })
            guard let rows = root[key] as? [Any] else { return old }
            return rows.compactMap { element in
                guard let row = element as? Object else { return nil }
                let saved = (row["id"] as? String).flatMap { oldByID[$0] } ?? [:]
                return repaired(row, defaults: defaults.merging(saved) { _, known in known }, as: type)
            }
        }
        let rawItems = root["items"] as? [Any]
        let hadItems = rawItems?.isEmpty == false
        let items = records("items", defaults: ["position": 0], as: SavedItem.self)
        let folders = records("folders", defaults: [:], as: SeriesFolder.self)
        if hadItems && items.isEmpty { return nil }
        root["items"] = items
        root["folders"] = folders

        // Codable represents UUID-keyed dictionaries as alternating key/value pairs.
        // One malformed resume or selection must not hide the other folders' history.
        func cleanMap<T: Decodable>(_ key: String, value: T.Type, repair: ((UUID, Any) -> Object?)? = nil) {
            guard let pairs = root[key] as? [Any] else { return }
            var valid: [Any] = []
            for i in stride(from: 0, to: pairs.count - pairs.count % 2, by: 2) {
                let pair = [pairs[i], pairs[i + 1]]
                if (try? decoder.decode([UUID: T].self, from: serialized(pair))) != nil {
                    valid.append(contentsOf: pair)
                } else if let key = pairs[i] as? String, let folder = UUID(uuidString: key),
                          let replacement = repair?(folder, pairs[i + 1]) {
                    valid.append(contentsOf: [key, replacement])
                }
            }
            root[key] = valid
        }
        cleanMap("savedSelections", value: UUID.self)
        cleanMap("completedSeries", value: SeriesCompletion.self)
        // Read primary clocks before row repair substituted a backup or a zero.
        struct ItemClock: Decodable {
            let id: UUID
            let position: Double
        }
        lazy var primaryClocks = Dictionary((rawItems ?? []).compactMap { raw -> (UUID, Double)? in
            guard let row = raw as? Object, let clock = try? decoder.decode(ItemClock.self, from: serialized(row)),
                  clock.position.isFinite, clock.position >= 0 else { return nil }
            return (clock.id, clock.position)
        }, uniquingKeysWith: { first, _ in first })
        cleanMap("resumes", value: FolderResume.self) { folder, raw in
            let saved = backup?.resumes?[folder]
            let rawID = (raw as? Object)?["itemID"] as? String
            guard let id = rawID.flatMap(UUID.init(uuidString:)) ?? saved?.itemID else { return nil }
            let backupTime = saved?.itemID == id ? saved?.seconds : nil
            guard let time = primaryClocks[id] ?? backupTime else { return nil }
            // restoreResume additionally requires that this item still belongs to this folder.
            return ["itemID": id.uuidString, "seconds": time]
        }
        cleanMap("folderPlaybackSettings", value: FolderPlaybackSettings.self)
        if let ids = root["collapsedFolderIDs"] as? [Any] {
            root["collapsedFolderIDs"] = ids.compactMap { ($0 as? String).flatMap(UUID.init(uuidString:))?.uuidString }
        }
        var defaults = fallback
        defaults["autoNext"] = defaults["autoNext"] ?? true
        guard let result = repaired(root, defaults: defaults, as: Self.self) else { return nil }
        return try? decoder.decode(Self.self, from: serialized(result))
    }
}
