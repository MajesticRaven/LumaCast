import SwiftUI

private enum EpisodeAudioSetting: Hashable {
    case folder, automatic, track(Int)
}

private struct SubtitleChoice: Identifiable {
    let id: Int
    let title: String

    @MainActor static func choices(for tracks: [MediaTrack]) -> [Self] {
        let choices = tracks.map { track in
            let language = FolderPlaybackSettings.languageCode(track.language).map(FolderPlaybackSettingsView.languageName)
            let name = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
            var parts = [language ?? L10n.text("Track #\(track.index)")]
            if !name.isEmpty, name.caseInsensitiveCompare(parts[0]) != .orderedSame { parts.append(name) }
            for role in track.subtitleRoles ?? [] {
                let detail: String
                switch role {
                case .forced: detail = L10n.text("Forced dialogue")
                case .hearingImpaired: detail = L10n.text("Hearing impaired")
                case .commentary: detail = L10n.text("Commentary")
                }
                if name.caseInsensitiveCompare(detail) != .orderedSame { parts.append(detail) }
            }
            return Self(id: track.index, title: parts.joined(separator: " · "))
        }
        let counts = choices.reduce(into: [String: Int]()) { $0[$1.title, default: 0] += 1 }
        return choices.map { choice in
            counts[choice.title] == 1 ? choice : Self(id: choice.id, title: L10n.text("\(choice.title) · #\(choice.id)"))
        }
    }
}

struct EpisodeDetails: View {
    @ObservedObject var store: PlayerStore
    let play: (UUID, EpisodePlaybackMode) -> Void

    var body: some View {
        if let item = store.selectedItem {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(item.title)
                            .font(.title.weight(.semibold)).lineLimit(3)
                            .textSelection(.enabled).help(item.url.lastPathComponent)
                        HStack {
                            if item.id == store.currentID && !store.phase.playingOrBuffering {
                                PlaybackClockView(clock: store.playbackClock) { _ in playbackButtons(for: item) }
                            } else {
                                playbackButtons(for: item)
                            }
                            Menu {
                                Button(L10n.text("Play Original")) { play(item.id, .original) }
                                Button(L10n.text("Play in Another Format")) { play(item.id, .remux) }
                                if store.selectedFolder?.directoryURL == nil {
                                    Button(L10n.text("Locate File…")) { pickFiles(store: store, replacing: item.id) }
                                }
                            } label: { Image(systemName: "ellipsis") }
                                .fixedSize().accessibilityLabel(L10n.text("More video actions"))
                        }
                    }.padding(.vertical, 4)
                }
                Section(L10n.text("Audio and subtitles")) { trackSettings(item) }
                Section(L10n.text("File details")) { fileInfo(item) }
            }
            .formStyle(.grouped)
        } else {
            ContentUnavailableView {
                Label(L10n.text("Watch on TV"), systemImage: "play.tv")
            } description: {
                Text(store.items.isEmpty
                    ? L10n.text("Videos from linked folders appear in the list automatically.")
                    : L10n.text("Choose a video from the list."))
            } actions: {
                if store.items.isEmpty {
                    Button(FolderAction.linkMenuTitle) {
                        NotificationCenter.default.post(name: .lumaCastLinkFolder, object: nil)
                    }.buttonStyle(.bordered)
                }
            }
        }
    }

    private func playbackButtons(for item: QueueItem) -> some View {
        let playing = item.id == store.currentID && store.phase.playingOrBuffering
        let preparing = store.preparingEpisodeID == item.id
        let reconnecting = item.id == store.currentID && store.phase == .reconnecting
        let resume = item.position.isFinite && item.position > 0
        let showRestart = resume && !preparing && !playing && !reconnecting
        let title: String
        if preparing { title = L10n.text("Preparing…") }
        else if reconnecting { title = L10n.text("Reconnecting…") }
        else if playing { title = L10n.text("On TV") }
        else if resume { title = L10n.text("Resume from \(clock(item.position))") }
        else if item.id == store.displayedPlaybackID && store.phase == .paused { title = L10n.text("Resume") }
        else if item.watched { title = L10n.text("Watch again") }
        else { title = store.device == nil ? L10n.text("Choose a TV") : L10n.text("Play on TV") }

        return HStack {
            Button { play(item.id, .automatic) } label: {
                Label(title, systemImage: playing ? "play.tv" : "play.fill")
            }
            .buttonStyle(.borderedProminent)
            .disabled(playing || preparing || reconnecting)
            .accessibilityLabel(title)
            .accessibilityValue(item.title)
            .accessibilityHint(store.device == nil ? L10n.text("Opens the TV list.") : "")
            .accessibilityIdentifier(showRestart ? "resume-selected-episode" : "play-selected-episode")

            if showRestart {
                Button(L10n.text("From the beginning")) { play(item.id, .fromBeginning) }
                    .buttonStyle(.bordered)
                    .accessibilityValue(item.title)
                    .accessibilityIdentifier("restart-selected-episode")
                    .help(L10n.text("Start “\(item.title)” at 0:00."))
            }
        }
    }

    @ViewBuilder private func trackSettings(_ item: QueueItem) -> some View {
        if !store.audioChoices.isEmpty {
            Picker(L10n.text("Audio track"), selection: Binding(get: {
                item.audioIndex.map(EpisodeAudioSetting.track) ?? (item.inheritsFolderAudio ? .folder : .automatic)
            }, set: { setting in
                switch setting {
                case .folder: store.selectAudio(nil, inheritFromFolder: true)
                case .automatic: store.selectAudio(nil)
                case .track(let index): store.selectAudio(index)
                }
            })) {
                Text(folderAudioTitle(item)).tag(EpisodeAudioSetting.folder)
                Text(item.info?.effectiveAudio(nil).map { L10n.text("Auto · \($0.label)") } ?? L10n.text("Auto · TV selects the track"))
                    .tag(EpisodeAudioSetting.automatic)
                ForEach(store.audioChoices) { Text($0.title).tag(EpisodeAudioSetting.track($0.id)) }
            }
            .disabled(store.trackControlsBusy(for: item.id))
        }
        let tracks = item.info?.subtitleTracks ?? []
        let hasSubtitleTracks = !tracks.isEmpty || item.externalSubtitle != nil || item.subtitleIndex != nil
        if hasSubtitleTracks {
            Toggle(L10n.text("Subtitles"), isOn: Binding(
                get: { item.subtitlesEnabled },
                set: { store.setSubtitlesEnabled($0, for: item.id) }
            ))
            .toggleStyle(.switch)
            .disabled(store.trackControlsBusy(for: item.id))
            .accessibilityIdentifier("file-subtitles-enabled")
            .help(L10n.text("This setting is saved for this video. You can change it during playback."))
        }
        if !tracks.isEmpty || (item.info != nil && item.subtitleIndex != nil) {
            Picker(L10n.text("Subtitle language"), selection: Binding(get: { item.subtitleIndex }, set: {
                store.selectSubtitleTrack($0, for: item.id)
            })) {
                Text(defaultSubtitleTitle(for: item, tracks: tracks)).tag(nil as Int?)
                ForEach(SubtitleChoice.choices(for: tracks)) { choice in
                    Text(choice.title).tag(Optional(choice.id))
                }
                if let missing = item.subtitleIndex, !tracks.contains(where: { $0.index == missing }) {
                    Text(L10n.text("Track #\(missing) is unavailable")).tag(Optional(missing)).disabled(true)
                }
            }
            .pickerStyle(.menu)
            .disabled(store.trackControlsBusy(for: item.id))
            .accessibilityIdentifier("file-subtitle-language")
            .help(item.subtitlesEnabled ? L10n.text("Choose a track for this video.") : L10n.text("Your selection is saved until you turn on subtitles."))
        }
        LabeledContent(L10n.text("Subtitle file")) {
            if let subtitle = item.externalSubtitle {
                Menu {
                    Button(L10n.text("Replace SRT…")) { pickSubtitle(for: item, store: store) }
                    Button(L10n.text("Remove File")) { store.setExternalSubtitle(nil, for: item.id) }
                } label: {
                    Text(subtitle.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                }
            } else {
                Button(L10n.text("Choose SRT…")) { pickSubtitle(for: item, store: store) }
            }
        }.disabled(store.trackControlsBusy(for: item.id)).help(L10n.text("The selected file is saved even when subtitles are off."))
        if let error = store.subtitleSelectionError, error.episode == item.id {
            Label(error.text, systemImage: "exclamationmark.triangle").font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func defaultSubtitleTitle(for item: QueueItem, tracks: [MediaTrack]) -> String {
        if item.externalSubtitle != nil { return L10n.text("External SRT") }
        if let preferred = store.settings(for: item).subtitleTrack, let chosen = preferred.match(in: tracks) {
            return L10n.text("Folder default · \(FolderPlaybackSettingsView.trackName(chosen))")
        }
        guard let code = store.preferredSubtitleLanguage(for: item) else { return L10n.text("Auto") }
        let language = FolderPlaybackSettingsView.languageName(code)
        if PlaybackSubtitles.preferred(code).resolved(in: tracks).index != nil { return L10n.text("Preferred language · \(language)") }
        return L10n.text("Auto · \(language) unavailable")
    }

    private func folderAudioTitle(_ item: QueueItem) -> String {
        let settings = store.settings(for: item)
        if let preferred = settings.audioTrack {
            if let chosen = preferred.match(in: item.info?.audioTracks ?? []) {
                return L10n.text("Folder default · \(FolderPlaybackSettingsView.trackName(chosen))")
            }
            return L10n.text("Auto · folder track unavailable")
        }
        guard let code = settings.audioLanguage else { return L10n.text("Folder default · Auto") }
        let language = FolderPlaybackSettingsView.languageName(code)
        if item.info?.audioTracks.contains(where: { FolderPlaybackSettings.languageCode($0.language) == code }) == true {
            return L10n.text("Folder default · \(language)")
        }
        return L10n.text("Folder default · Auto (language unavailable)")
    }

    @ViewBuilder private func fileInfo(_ item: QueueItem) -> some View {
        LabeledContent(L10n.text("File"), value: item.url.lastPathComponent)
            .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
        if item.availability != .available {
            Label(item.availability == .offline ? L10n.text("The volume is offline or inaccessible.") :
                  L10n.text("The file is missing."), systemImage: "exclamationmark.triangle")
            Button(L10n.text("Locate File…")) { pickFiles(store: store, replacing: item.id) }
            Button(L10n.text("Retry")) { store.requestMetadata(for: item.id) }
        } else if let failure = store.selectedProbeError, failure.id == item.id {
            Label(failure.reason, systemImage: "exclamationmark.triangle")
            Button(L10n.text("Retry")) { store.requestMetadata(for: item.id) }
        } else if let info = item.info {
            if info.width > 0, info.height > 0 {
                LabeledContent(L10n.text("Resolution"), value: "\(info.width) × \(info.height)")
            }
            if !info.videoCodec.isEmpty { LabeledContent(L10n.text("Video codec"), value: info.videoDescription) }
            if !info.hdr.isEmpty { LabeledContent(L10n.text("Dynamic range"), value: info.hdr) }
            if store.device == nil || store.device?.model.uppercased().contains("S92C") == true {
                LabeledContent(L10n.text("Samsung S92C mode"), value: info.samsungVideoMode)
                    .help(L10n.text("This is an estimate. Check the TV for the actual mode."))
                if let reason = info.samsungVideoLimitation { Text(reason).font(.callout).foregroundStyle(.secondary) }
            }
            if info.duration > 0 { LabeledContent(L10n.text("Duration"), value: clock(info.duration)) }
        }
        LabeledContent(L10n.text("Folder"), value: item.url.deletingLastPathComponent().lastPathComponent)
            .lineLimit(2).truncationMode(.middle).help(item.url.deletingLastPathComponent().path)
    }
}
