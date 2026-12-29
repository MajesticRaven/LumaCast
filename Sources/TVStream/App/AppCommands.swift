import SwiftUI

private struct EpisodeListFilterKey: FocusedValueKey {
    typealias Value = EpisodeFilter
}

extension FocusedValues {
    var episodeListFilter: EpisodeFilter? {
        get { self[EpisodeListFilterKey.self] }
        set { self[EpisodeListFilterKey.self] = newValue }
    }
}

extension PlayerStore {
    fileprivate func canMoveSelectedRow(_ offset: Int) -> Bool {
        guard canEditLibrary, selectedFolder?.directoryURL == nil, let location = index(selection), location.queue == displayedQueue else { return false }
        return items.indices.contains(location.row + offset)
    }

    fileprivate func moveSelectedRow(_ offset: Int) {
        guard let location = index(selection), location.queue == displayedQueue,
              items.indices.contains(location.row + offset) else { return }
        move(from: IndexSet(integer: location.row), to: location.row + offset + (offset > 0 ? 1 : 0))
    }

    func removeSelectedRow() {
        if let selection { remove([selection]) }
    }
}

struct QueueCommands: Commands {
    @ObservedObject var store: PlayerStore
    @FocusedValue(\.episodeListFilter) private var filter

    private var canRemoveSelection: Bool {
        guard store.canEditLibrary, store.selectedFolder?.directoryURL == nil, let selected = store.selectedItem else { return false }
        return filter?.matches(selected) != false
    }

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button(store.importVideosTitle + "…") { pickFiles(store: store) }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(!store.canEditLibrary || store.selectedFolder?.directoryURL != nil)
            Button(L10n.text("New Folder…")) {
                NotificationCenter.default.post(name: .lumaCastNewFolder, object: nil)
            }.keyboardShortcut("n", modifiers: [.command, .shift]).disabled(!store.canEditLibrary)
            Button(FolderAction.linkMenuTitle) {
                NotificationCenter.default.post(name: .lumaCastLinkFolder, object: nil)
            }.keyboardShortcut("o", modifiers: [.command, .shift]).disabled(!store.canEditLibrary)
        }
        CommandMenu(L10n.text("Queue")) {
            Button(L10n.text("Move Up")) { store.moveSelectedRow(-1) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                .disabled(filter?.isActive == true || !store.canMoveSelectedRow(-1))
            Button(L10n.text("Move Down")) { store.moveSelectedRow(1) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                .disabled(filter?.isActive == true || !store.canMoveSelectedRow(1))
            Divider()
            Button(L10n.text("Remove from Queue")) { store.removeSelectedRow() }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(!canRemoveSelection)
        }
    }
}

struct PlaybackCommands: Commands {
    @ObservedObject var store: PlayerStore

    var body: some Commands {
        CommandMenu(L10n.text("Playback")) {
            Button(store.primaryTransportTitle) {
                primaryTransportAction(store)
            }
            .keyboardShortcut(.space, modifiers: [])
            .disabled(!store.canUsePrimaryTransport)
            Button(L10n.text("Previous video")) { store.skip(-1) }
                .keyboardShortcut(.leftArrow, modifiers: .command)
                .disabled(!store.canSkip(-1))
            Button(L10n.text("Next video")) { store.skip(1) }
                .keyboardShortcut(.rightArrow, modifiers: .command)
                .disabled(!store.canSkip(1))
            Button(L10n.text("Stop streaming")) { store.stopPlayback() }.disabled(!store.canStopPlayback)
            Button(L10n.text("Back 10 seconds")) { store.rewindTenSeconds() }
                .keyboardShortcut(.leftArrow, modifiers: .option)
                .disabled(!store.canSeek)
            Button(L10n.text("Jump to Time…")) {
                NotificationCenter.default.post(name: .lumaCastShowTimeJump, object: nil)
            }
            .keyboardShortcut("j", modifiers: .command)
            .disabled(!store.canSeek)
            Divider()
            Button(L10n.text("Refresh TV List")) { store.refreshDevices() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!store.canEditLibrary)
        }
    }
}

extension PlayerStore {
    var canUsePrimaryTransport: Bool {
        canEditLibrary && !isBusy && !requiresTakeover && (currentID != nil || selection != nil || !items.isEmpty)
    }

    var primaryTransportTitle: String {
        if nextEpisodeCountdown != nil { return L10n.text("Play next episode now") }
        if device == nil || phase == .awaitingDevice { return L10n.text("Choose a TV…") }
        if phase.playingOrBuffering { return L10n.text("Pause") }
        return phase == .paused ? L10n.text("Continue watching") : L10n.text("Play")
    }
}

@MainActor
func primaryTransportAction(_ store: PlayerStore) {
    guard store.canUsePrimaryTransport else { return }
    if store.nextEpisodeCountdown != nil {
        store.playNextEpisodeNow()
        return
    }
    if store.device == nil || store.phase == .awaitingDevice {
        let id = store.currentID ?? store.selection ?? store.items.first?.id
        NotificationCenter.default.post(name: .lumaCastChooseDevice, object: id)
        return
    }
    switch store.phase {
    case .playing, .buffering, .paused: store.togglePause()
    case .ended: store.play(store.selection ?? store.currentID)
    case .preparing, .reconnecting: break
    default: store.play(store.selection ?? store.currentID ?? store.items.first?.id)
    }
}

extension Notification.Name {
    static let lumaCastShowTimeJump = Notification.Name("LumaCast.showTimeJump")
    static let lumaCastChooseDevice = Notification.Name("LumaCast.chooseDevice")
    static let lumaCastNewFolder = Notification.Name("LumaCast.newFolder")
    static let lumaCastLinkFolder = Notification.Name("LumaCast.linkFolder")
}
