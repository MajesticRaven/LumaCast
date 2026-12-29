import SwiftUI

struct PlaybackLanguagePicker: View {
    let title: String
    let defaultTitle: String
    @Binding var selection: String?

    private static let locale = InterfaceLanguage.active.locale
    private static let common = InterfaceLanguage.active == .english ? ["en", "ru", "uk"] : ["ru", "uk", "en"]
    private static let names = Dictionary(uniqueKeysWithValues: Locale.LanguageCode.isoLanguageCodes
        .map(\.identifier).filter { $0.count == 2 }.map { ($0, languageName($0)) })
    private static let others = names.keys.filter { !common.contains($0) }.sorted {
        names[$0]!.compare(names[$1]!, locale: locale) == .orderedAscending
    }

    static func languageName(_ code: String) -> String {
        (locale.localizedString(forLanguageCode: code) ?? code).capitalized(with: locale)
    }

    var body: some View {
        Picker(title, selection: $selection) {
            Text(defaultTitle).tag(nil as String?)
            Divider()
            ForEach(Self.common, id: \.self) { code in
                Text(Self.names[code] ?? code).tag(Optional(code))
            }
            Divider()
            ForEach(Self.others, id: \.self) { code in
                Text(Self.names[code] ?? code).tag(Optional(code))
            }
            ForEach(nonstandardCodes, id: \.self) { code in
                Text(Self.languageName(code)).tag(Optional(code))
            }
        }
    }

    private var nonstandardCodes: [String] {
        [selection].compactMap { $0 }
            .filter { Self.names[$0] == nil }.sorted()
    }
}

struct FolderPlaybackSettingsView: View {
    @ObservedObject var store: PlayerStore
    let queue: UUID
    let name: String
    @StateObject private var scan = TrackScan()

    private final class TrackScan: ObservableObject {
        @Published var result: ScanResult?
        @Published var processed = 0
        @Published var attempt = 0
    }

    private struct ScanResult {
        let input: ScanInput
        let options: FolderTrackOptions?
        let error: String?
    }

    private struct ScanInput: Hashable {
        let queue: UUID
        let offline: Bool
        let revision: Int
        let count: Int
        let attempt: Int
    }

    static func languageName(_ code: String) -> String { PlaybackLanguagePicker.languageName(code) }

    static func trackName(_ track: MediaTrack) -> String {
        let identity = FolderTrack(track)
        let title = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let language = identity.language.map(languageName)
        var names = [language ?? (title.isEmpty ? L10n.text("No language specified") : title)]
        if language != nil, !title.isEmpty, title.caseInsensitiveCompare(names[0]) != .orderedSame { names.append(title) }
        if identity.roles.contains(.forced) { names.append(L10n.text("Forced dialogue")) }
        if identity.roles.contains(.hearingImpaired), title.uppercased() != "SDH" { names.append(L10n.text("Hearing impaired")) }
        if identity.roles.contains(.commentary) { names.append(L10n.text("Commentary")) }
        return names.joined(separator: " · ")
    }

    private func binding<Value>(_ field: WritableKeyPath<FolderPlaybackSettings, Value>) -> Binding<Value> {
        Binding {
            (store.folderPlaybackSettings[queue] ?? .init())[keyPath: field]
        } set: { value in
            var current = store.folderPlaybackSettings[queue] ?? .init()
            current[keyPath: field] = value
            store.setFolderSettings(current, in: queue)
        }
    }

    private var scanInput: ScanInput {
        ScanInput(queue: queue, offline: store.folderUnavailable(queue), revision: store.trackRevisions[queue] ?? 0,
                  count: store.queues[queue]?.count ?? 0, attempt: scan.attempt)
    }

    var body: some View {
        let input = scanInput
        let finished = scan.result?.input == input
        let options = finished ? scan.result?.options : nil
        let settings = store.folderPlaybackSettings[queue] ?? .init()
        VStack(alignment: .leading, spacing: 14) {
            Text(name).font(.headline).lineLimit(2)
            Form {
                trackMenu(L10n.text("Audio"), tracks: options?.audio ?? [], selected: settings.audioTrack,
                          legacyLanguage: settings.audioLanguage, defaultTitle: L10n.text("Auto"), finished: options != nil,
                          identifier: "folder-audio-language") { track in
                    guard track == nil || !input.offline && input == scanInput else { return }
                    var update = store.folderPlaybackSettings[queue] ?? .init()
                    update.audioTrack = track
                    update.audioLanguage = nil
                    store.setFolderSettings(update, in: queue)
                }
                trackMenu(L10n.text("Subtitles"), tracks: options?.subtitles ?? [], selected: settings.subtitleTrack,
                          legacyLanguage: settings.subtitleLanguage, defaultTitle: inheritedSubtitleTitle, finished: options != nil,
                          identifier: "folder-subtitle-language") { track in
                    guard track == nil || !input.offline && input == scanInput else { return }
                    var update = store.folderPlaybackSettings[queue] ?? .init()
                    update.subtitleTrack = track
                    update.subtitleLanguage = nil
                    store.setFolderSettings(update, in: queue)
                }
                Picker(L10n.text("Next episode"), selection: binding(\.nextEpisode)) {
                    Text(L10n.text("App default · \(store.preferences.nextEpisode.title)")).tag(nil as NextEpisodeMode?)
                    Divider()
                    ForEach(NextEpisodeMode.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                }
                .accessibilityIdentifier("folder-next-episode")
            }
            .pickerStyle(.menu)
            if input.offline {
                Text(L10n.text("Folder unavailable.")).font(.caption).foregroundStyle(.secondary)
            } else if input.count > 0 {
                scanStatus(finished: finished, options: options)
            }
        }
        .padding(16)
        .frame(width: 490)
        .task(id: input) {
            guard !input.offline else { return }
            scan.processed = 0
            let ids = (store.queues[input.queue] ?? []).map(\.id)
            do {
                let options = try await store.commonTracks(in: input.queue, ids: ids) { count in
                    if !Task.isCancelled, input == scanInput { scan.processed = count }
                }
                guard !Task.isCancelled, input == scanInput else { return }
                scan.result = ScanResult(input: input, options: options, error: nil)
            } catch {
                guard !Task.isCancelled, input == scanInput else { return }
                scan.result = ScanResult(input: input, options: nil, error: error.localizedDescription)
            }
        }
    }

    private func trackMenu(_ title: String, tracks: [MediaTrack], selected: FolderTrack?, legacyLanguage: String?,
                           defaultTitle: String, finished: Bool, identifier: String,
                           choose: @escaping (FolderTrack?) -> Void) -> some View {
        let selectedTitle: String
        if let selected {
            selectedTitle = selected.match(in: tracks).map(Self.trackName)
                ?? (finished ? L10n.text("Track unavailable in some videos") :
                        (selected.title.isEmpty ? selected.language.map(Self.languageName) ?? L10n.text("Saved track") : selected.title))
        } else {
            selectedTitle = legacyLanguage.map { L10n.text("\(Self.languageName($0)) · by language") } ?? defaultTitle
        }
        return LabeledContent(title) {
            Menu {
                choice(defaultTitle, isSelected: selected == nil && legacyLanguage == nil) { choose(nil) }
                if !tracks.isEmpty { Divider() }
                ForEach(tracks, id: \.index) { track in
                    let identity = FolderTrack(track)
                    choice(Self.trackName(track), isSelected: selected == identity) { choose(identity) }
                }
            } label: {
                Text(selectedTitle).lineLimit(1).truncationMode(.tail)
            }
            .accessibilityLabel(title)
            .accessibilityValue(selectedTitle)
            .accessibilityIdentifier(identifier)
        }
    }

    private func choice(_ name: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if isSelected { Label(name, systemImage: "checkmark") }
            else { Text(name) }
        }
    }

    @ViewBuilder private func scanStatus(finished: Bool, options: FolderTrackOptions?) -> some View {
        if !finished {
            HStack(spacing: 7) {
                ProgressView(value: Double(scan.processed), total: Double(max(1, scanInput.count))).controlSize(.mini)
                Text(L10n.text("Checking tracks in all videos…"))
                Text("\(scan.processed)/\(scanInput.count)").monospacedDigit()
            }.font(.caption).foregroundStyle(.secondary)
        } else if options == nil {
            Text(scan.result?.error ?? L10n.text("Could not read tracks from all videos.")).font(.caption).foregroundStyle(.secondary)
            Button(L10n.text("Retry")) { scan.attempt &+= 1 }
        } else if options?.audio.isEmpty == true, options?.subtitles.isEmpty == true {
            Text(L10n.text("The videos in this folder have no tracks in common.")).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var inheritedSubtitleTitle: String {
        let preference = store.preferences.subtitleLanguage.map(Self.languageName) ?? L10n.text("Auto")
        return L10n.text("App default · \(preference)")
    }
}
