import SwiftUI

private func parseTimecode(_ text: String) -> Double? {
    let fields = text.trimmingCharacters(in: .whitespacesAndNewlines)
        .split(separator: ":", omittingEmptySubsequences: false)
    guard (2...3).contains(fields.count), (1...6).contains(fields[0].count),
          fields.dropFirst().allSatisfy({ $0.count == 2 }),
          fields.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
    let values = fields.compactMap { Int($0) }
    guard values.count == fields.count, values.dropFirst().allSatisfy({ $0 < 60 }) else { return nil }
    return Double(values.reduce(0) { $0 * 60 + $1 })
}

func clock(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0, seconds < 10_000_000 else { return "—" }
    let value = Int(seconds)
    return value >= 3600
        ? String(format: "%d:%02d:%02d", value / 3600, value / 60 % 60, value % 60)
        : String(format: "%d:%02d", value / 60, value % 60)
}

/// Only the timestamp controls need to redraw when the receiver reports a position.
struct PlaybackClockView<Content: View>: View {
    @ObservedObject var clock: PlaybackClock
    @ViewBuilder var content: (PlaybackClock) -> Content

    var body: some View { content(clock) }
}

struct TransportBar: View {
    @ObservedObject var store: PlayerStore
    let showDevices: (UUID?) -> Void
    @ViewState private var showingError = false
    @ObservedObject private var inactivity = ToolCommand.Inactivity.shared

    private var stateLabel: String {
        switch store.phase {
        case .idle:
            guard store.selection != nil else { return L10n.text("No video selected") }
            return store.device == nil ? L10n.text("No TV selected") : L10n.text("Ready to play")
        case .preparing: return L10n.text("Preparing…")
        case .playing: return L10n.text("Playing")
        case .buffering: return L10n.text("Buffering video…")
        case .paused: return L10n.text("Pause")
        case .reconnecting: return L10n.text("Reconnecting…")
        case .awaitingDevice: return store.device == nil ? L10n.text("No TV selected") : L10n.text("Playback stopped")
        case .ended: return L10n.text("Playback ended")
        case .failed: return L10n.text("Playback error")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let next = store.nextEpisodeCountdown, let item = store.item(next.nextID) {
                nextEpisodeBanner(next, title: item.title)
            } else {
                transportControls
            }
        }.padding(.horizontal, 26).padding(.vertical, 15)
            .background(.bar)
            .onChange(of: store.phase) {
                if store.phase != .failed { showingError = false }
            }
    }

    private func nextEpisodeBanner(_ next: NextEpisode, title: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            TimelineView(.periodic(from: next.countdownStart, by: 1)) { tick in
                let seconds = max(0, Int(ceil(NextEpisode.delay - tick.date.timeIntervalSince(next.countdownStart))))
                Label(L10n.text("Next episode in \(seconds) s"), systemImage: "forward.end")
                    .font(.caption.weight(.semibold)).monospacedDigit().foregroundStyle(.secondary)
            }
            Text(title).font(.callout.weight(.medium)).lineLimit(2)
            HStack {
                Button(L10n.text("Play now")) { store.playNextEpisodeNow() }
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("next-episode-play")
                Button(L10n.text("Cancel")) { store.cancelNextEpisode() }
                    .accessibilityIdentifier("next-episode-cancel")
            }.controlSize(.small)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var transportControls: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                HStack(spacing: 8) {
                    if store.phase == .failed { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    else if store.isBusy { ProgressView().controlSize(.mini) }
                    else { Circle().fill(store.phase.playingOrBuffering ? Color.accentColor : Color.secondary).frame(width: 6, height: 6) }
                    Text(stateLabel).font(.caption.weight(.semibold))
                }
                Spacer()
                if store.phase != .preparing, store.activeItem != nil, !store.delivery.isEmpty {
                    Text(store.delivery).font(.caption2).lineLimit(1).foregroundStyle(Color.secondary).help(store.delivery)
                }
            }
            if let active = store.item(store.preparingEpisodeID) ?? store.activeItem {
                Text(active.title).lineLimit(1).truncationMode(.middle).font(.callout.weight(.medium))
            }
            if store.phase == .failed, !store.message.isEmpty, store.message != stateLabel {
                HStack(alignment: .firstTextBaseline) {
                    Text(store.message).font(.callout)
                        .lineLimit(2).textSelection(.enabled)
                        .accessibilityIdentifier("playback-error-message")
                    Spacer(minLength: 4)
                    Button(L10n.text("Details…")) { showingError = true }
                        .controlSize(.small)
                        .popover(isPresented: $showingError) {
                            ScrollView {
                                Text(store.message).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(14)
                            }
                            .frame(width: 360).frame(maxHeight: 240)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                }
            } else if !store.message.isEmpty && store.message != stateLabel {
                Text(store.message).font(.caption).foregroundStyle(Color.secondary)
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true).help(store.message)
            }
            if let progress = store.preparationProgress, store.phase == .preparing {
                ProgressView(value: max(0, min(1, progress))).progressViewStyle(.linear)
                    .accessibilityLabel(L10n.text("Preparation progress"))
            }
            if inactivity.stalled != nil && store.canCancelPreparation {
                HStack {
                    Text(L10n.text("Video preparation has stopped making progress.")).font(.caption)
                    Button(L10n.text("Keep Waiting")) { inactivity.wait() }
                }
            }
            if store.canCancelPreparation {
                Button(L10n.text("Cancel preparation")) { store.cancelPreparation() }
                    .buttonStyle(.bordered).controlSize(.small)
                    .accessibilityIdentifier("cancel-video-preparation")
            }
            if store.canRestartStream {
                Button(L10n.text("Restart stream")) { store.restartStream() }.controlSize(.small)
            }
            if store.phase == .awaitingDevice || store.canRestartFromBeginning {
                HStack {
                    if store.phase == .awaitingDevice {
                        Button(L10n.text("Choose a TV…")) { showDevices(store.currentID ?? store.selection) }
                    }
                    if store.canRestartFromBeginning {
                        Button(L10n.text("Start from the beginning")) { store.restartFromBeginning() }
                    }
                }.controlSize(.small)
            }
            PlaybackSeekBar(store: store)
            if let previous = store.positionBeforeRemoteRewind, store.canSeek {
                Button(L10n.text("Return to \(clock(previous))")) { store.returnToPositionBeforeRemoteRewind() }
                    .buttonStyle(.bordered).controlSize(.small)
                    .accessibilityIdentifier("undo-remote-rewind")
            }
            HStack(spacing: 23) {
                Spacer()
                transportButton("backward.end.fill", L10n.text("Previous video")) { store.skip(-1) }
                    .disabled(!store.canSkip(-1))
                transportButton("gobackward.10", L10n.text("Back 10 seconds (⌥←)")) { store.rewindTenSeconds() }
                    .disabled(!store.canSeek)
                    .accessibilityIdentifier("rewind-ten-seconds")
                Button { primaryTransportAction(store) } label: {
                    Image(systemName: store.phase.playingOrBuffering ? "pause.fill" : "play.fill")
                        .font(.body.weight(.semibold))
                        .frame(width: 26, height: 26)
                }.buttonStyle(.borderedProminent).buttonBorderShape(.circle)
                    .disabled(!store.canUsePrimaryTransport)
                    .help(store.primaryTransportTitle)
                    .accessibilityLabel(store.primaryTransportTitle)
                transportButton("forward.end.fill", L10n.text("Next video")) { store.skip(1) }
                    .disabled(!store.canSkip(1))
                Spacer()
            }
            .overlay(alignment: .trailing) {
                if store.canStopPlayback {
                    transportButton("stop.fill", L10n.text("Stop streaming")) { store.stopPlayback() }
                        .accessibilityIdentifier("stop-playback")
                }
            }
        }
    }

    private func transportButton(_ symbol: String, _ text: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 26, height: 28) }
            .buttonStyle(.borderless).help(text).accessibilityLabel(text)
    }
}

private struct PlaybackSeekBar: View {
    @ObservedObject var store: PlayerStore
    @ViewState private var timelineStart = Date()
    @ViewState private var scrubPosition: Double?
    @ViewState private var showingTimeJump = false
    @ViewState private var jumpText = ""
    @ViewState private var jumpError = ""

    var body: some View {
        Group {
            if store.phase == .playing {
                TimelineView(.periodic(from: timelineStart, by: 1)) { tick in
                    seekBar(position: store.displayPosition(at: tick.date))
                }
            } else {
                PlaybackClockView(clock: store.playbackClock) { clock in
                    seekBar(position: clock.position)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .lumaCastShowTimeJump)) { _ in openTimeJump() }
        .onChange(of: store.currentID) {
            scrubPosition = nil
            showingTimeJump = false
        }
    }

    private func seekBar(position: Double) -> some View {
        let value = scrubPosition ?? position
        let timestamp = clock(value)
        let upperBound = store.duration.isFinite && store.duration > 0 ? store.duration : 1
        return HStack(spacing: 10) {
            Button(action: openTimeJump) {
                Text(timestamp).font(.caption.monospacedDigit())
                    .padding(.vertical, 4).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(canSeek ? Color.accentColor : Color.secondary)
            .disabled(!canSeek).help(L10n.text("Jump to time… (⌘J)"))
            .accessibilityLabel(L10n.text("Jump to time"))
            .accessibilityValue(timestamp)
            .accessibilityIdentifier("jump-time-open")
            .popover(isPresented: $showingTimeJump, arrowEdge: .top) { timeJumpPopover }
            Slider(value: Binding(get: {
                let current = scrubPosition ?? position
                return min(max(0, current.isFinite ? current : 0), upperBound)
            }, set: { scrubPosition = $0 }), in: 0...upperBound) { editing in
                if !editing, let target = scrubPosition {
                    scrubPosition = nil
                    store.seek(target)
                }
            }
            .disabled(!canSeek)
            .accessibilityLabel(L10n.text("Playback position"))
            Text(store.duration > 0 ? clock(store.duration) : "—").font(.caption.monospacedDigit()).foregroundStyle(Color.secondary)
        }
    }

    private var canSeek: Bool {
        store.canSeek
    }

    private func openTimeJump() {
        guard canSeek else { return }
        jumpText = clock(store.displayPosition(at: .now))
        jumpError = ""
        showingTimeJump = true
    }

    private var timeJumpPopover: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(L10n.text("Jump to time")).font(.headline)
            TextField(L10n.text("M:SS or H:MM:SS"), text: $jumpText).textFieldStyle(.roundedBorder)
                .font(.body.monospacedDigit()).onSubmit { commitTimeJump() }
                .accessibilityLabel(L10n.text("Playback time")).accessibilityIdentifier("jump-time-input")
            Text(jumpError.isEmpty ? L10n.text("From 0:00 to \(clock(store.duration))") : jumpError)
                .font(.caption).foregroundStyle(jumpError.isEmpty ? Color.secondary : Color.red)
            HStack {
                Spacer()
                Button(L10n.text("Jump")) { commitTimeJump() }.keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("jump-time-submit")
            }
        }.padding(15).frame(width: 240)
    }

    private func commitTimeJump() {
        guard showingTimeJump else { return }
        guard canSeek else { showingTimeJump = false; return }
        guard let seconds = parseTimecode(jumpText) else {
            jumpError = L10n.text("Enter a time such as 05:00 or 1:02:30.")
            return
        }
        guard seconds <= store.duration else {
            jumpError = L10n.text("Enter a time between 0:00 and \(clock(store.duration)).")
            return
        }
        showingTimeJump = false
        scrubPosition = nil
        store.seek(seconds)
    }
}
