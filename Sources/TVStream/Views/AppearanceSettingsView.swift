import SwiftUI

struct AppearanceSettingsView: View {
    @ObservedObject var settings: AppearanceSettings
    @ObservedObject var store: PlayerStore
    @AppStorage(InterfaceLanguage.preferenceKey) private var interfaceLanguage: InterfaceLanguage = .english

    private static let version: String? = {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else { return nil }
        guard let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return version }
        return "\(version) (\(build))"
    }()

    private static let diagnostics: String? = {
        guard let url = Bundle.main.url(forResource: "LumaCastBuild", withExtension: "plist"),
              let data = try? Data(contentsOf: url),
              let report = try? PropertyListDecoder().decode([String: String].self, from: data) else { return nil }
        return [["revision", "state", "fingerprint"], ["source"], ["ffmpeg", "ffmpegArch"], ["ffprobe", "ffprobeArch"]]
            .map { $0.compactMap { report[$0] }.joined(separator: " · ") }.joined(separator: "\n")
    }()

    var body: some View {
        Form {
            Section(L10n.text("Playback settings")) {
                PlaybackLanguagePicker(title: L10n.text("Subtitle language"), defaultTitle: L10n.text("Auto"), selection: $store.preferences.subtitleLanguage)
                    .help(L10n.text("Language of the embedded track when subtitles are on."))
                    .accessibilityIdentifier("preferred-subtitle-language")
                Picker(L10n.text("Continue watching"), selection: $store.preferences.resumeRewind) {
                    ForEach(ResumeRewind.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("resume-rewind")
                Picker(L10n.text("Next episode"), selection: $store.preferences.nextEpisode) {
                    ForEach(NextEpisodeMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("next-episode")
                Picker(L10n.text("Mark video as watched"), selection: $store.preferences.watchedRule) {
                    ForEach(WatchedRule.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("watched-rule")
            }
            Section(L10n.text("Application")) {
                Picker(L10n.text("Interface language"), selection: $interfaceLanguage) {
                    ForEach(InterfaceLanguage.allCases) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("interface-language")
                if interfaceLanguage != InterfaceLanguage.active {
                    Text(L10n.text("Quit and reopen LumaCast to apply the interface language."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Picker(L10n.text("Appearance"), selection: $settings.theme) {
                    ForEach(AppTheme.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("appearance-theme")
                Picker(L10n.text("Keep display awake"), selection: $store.preferences.keepAwake) {
                    ForEach(KeepAwakeMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("keep-awake")
                if let version = Self.version {
                    LabeledContent(L10n.text("LumaCast version")) {
                        Text(version)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("app-version")
                        if let diagnostics = Self.diagnostics {
                            Text(diagnostics).font(.caption.monospaced()).textSelection(.enabled)
                                .accessibilityIdentifier("build-diagnostics")
                        }
                    }
                }
            }
        }
        .disabled(!store.canEditLibrary)
        .formStyle(.grouped)
        .pickerStyle(.menu)
        .frame(width: 550, height: 500)
    }
}
