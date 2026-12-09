import SwiftUI
import UniformTypeIdentifiers

struct EpisodeList: View {
    @ObservedObject var store: PlayerStore
    let play: (UUID, EpisodePlaybackMode) -> Void
    let resume: (_ folderID: UUID?, _ episodeID: UUID) -> Void
    @ViewState private var dropping = false
    @ViewState private var showFolderSettings = false
    @StateObject private var scrollMemory = EpisodeScrollMemory()

    var body: some View {
        let folderID = store.selectedFolderID
        let count = store.items.count
        let filter = Binding(get: { scrollMemory.filter(in: folderID) }, set: { scrollMemory.setFilter($0, in: folderID) })
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(store.selectedFolder?.name ?? L10n.text("Main queue"))
                        .font(.title3.weight(.semibold)).lineLimit(2)
                    Text(L10n.text("\(count) videos"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button {
                    showFolderSettings.toggle()
                } label: { Image(systemName: "slider.horizontal.3") }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("folder-playback-settings")
                .accessibilityLabel(folderID == nil ? L10n.text("Queue settings") : L10n.text("Folder settings"))
                .help(folderID == nil ? L10n.text("Queue settings") : L10n.text("Folder settings"))
                .popover(isPresented: $showFolderSettings) {
                    FolderPlaybackSettingsView(store: store, queue: store.displayedQueue, name: store.selectedFolder?.name ?? L10n.text("Main queue"))
                }
                if store.selectedFolder?.directoryURL == nil {
                    Menu {
                        Button(store.importVideosTitle + "…", systemImage: "film.stack") { pickFiles(store: store) }
                        Button(FolderAction.linkMenuTitle, systemImage: "folder.badge.gearshape") {
                            NotificationCenter.default.post(name: .lumaCastLinkFolder, object: nil)
                        }
                    } label: { Image(systemName: "plus") }
                    .menuStyle(.borderlessButton).fixedSize()
                    .accessibilityLabel(L10n.text("Add to library"))
                    .accessibilityIdentifier("add-videos-menu")
                    .help(L10n.text("Add videos or link a folder"))
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            if !store.items.isEmpty {
                HStack(spacing: 7) {
                    EpisodeSearchField(text: filter.query)
                    Toggle(isOn: filter.unwatchedOnly) {
                        Label(L10n.text("Unwatched only"), systemImage: "line.3.horizontal.decrease")
                    }
                    .toggleStyle(.button).labelStyle(.iconOnly)
                    .accessibilityIdentifier("filter-unwatched")
                    .help(L10n.text("Unwatched only"))
                }
                .padding(.horizontal, 12).padding(.bottom, 10)
            }
            if let item = store.resumeItem(in: store.selectedFolderID) {
                Group {
                    if item.id == store.currentID {
                        PlaybackClockView(clock: store.playbackClock) { _ in
                            resumeButton(for: item, in: store.selectedFolderID)
                        }
                    } else {
                        resumeButton(for: item, in: store.selectedFolderID)
                    }
                }
                .padding(.horizontal, 12).padding(.bottom, 10)
            }
            Divider()
            if store.items.isEmpty {
                emptyQueue
            } else {
                QueueTable(store: store, play: play, locate: { pickFiles(store: store, replacing: $0) },
                           metadataViewport: store.setMetadataViewport, scrollMemory: scrollMemory,
                           filter: filter.wrappedValue)
            }
            if let folder = store.selectedFolder, let url = folder.directoryURL {
                Divider()
                folderLocation(folder, url: url)
            }
        }
        .onReceive(store.$folders, perform: scrollMemory.discardRemovedFolders)
        .focusedSceneValue(\.episodeListFilter, filter.wrappedValue)
    }

    private func resumeButton(for item: QueueItem, in folderID: UUID?) -> some View {
        let time = clock(item.position)
        return Button { resume(folderID, item.id) } label: {
            HStack(spacing: 9) {
                Image(systemName: "play.circle.fill").font(.title2).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text("Continue watching")).font(.callout.weight(.semibold))
                    Text(item.title).font(.caption).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 2)
                Text(time).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 3)
        }
        .buttonStyle(.bordered)
        .disabled(store.preparingEpisodeID == item.id)
        .accessibilityLabel(L10n.text("Continue watching"))
        .accessibilityValue(L10n.text("\(item.title), from \(time)"))
        .accessibilityIdentifier("resume-folder-playback")
        .help(L10n.text("Resume “\(item.title)” from \(time)"))
    }

    private var emptyQueue: some View {
        let linked = store.selectedFolder?.directoryURL != nil
        return VStack(spacing: 8) {
            Image(systemName: linked ? "folder" : "film.stack")
                .font(.system(size: 28, weight: .light)).foregroundStyle(.secondary)
            Text(linked ? L10n.text("No episodes in this folder yet") : L10n.text("The queue is empty")).font(.headline)
            Text(linked ? L10n.text("Add videos to the folder on your Mac.") : L10n.text("Drag a video or folder here from Finder."))
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if !linked {
                Button(store.importVideosTitle + "…") { pickFiles(store: store) }.padding(.top, 3)
            }
        }
        .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $dropping) { importDrop($0, into: store) }
        .overlay {
            if dropping, !linked {
                RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(4).allowsHitTesting(false)
            }
        }
    }

    private func folderLocation(_ folder: SeriesFolder, url: URL) -> some View {
        HStack {
            Image(systemName: store.folderUnavailable(folder.id) ? "exclamationmark.triangle" : "folder")
            VStack(alignment: .leading, spacing: 2) {
                Text(store.folderUnavailable(folder.id) ? L10n.text("Folder unavailable") : L10n.text("Folder"))
                Text(url.path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            }
            Spacer(minLength: 2)
            Button { store.refreshLinkedFolder(folder.id) } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless).help(L10n.text("Refresh this folder"))
                .accessibilityLabel(L10n.text("Refresh this folder"))
        }
        .font(.caption).help(url.path)
        .padding(.horizontal, 14).padding(.vertical, 12)
    }
}

private struct EpisodeSearchField: NSViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = L10n.text("Find an episode")
        field.setAccessibilityLabel(L10n.text("Find an episode in this folder"))
        field.setAccessibilityIdentifier("episode-search")
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.updateQuery(_:))
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
    }

    @MainActor final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: EpisodeSearchField
        init(_ parent: EpisodeSearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField { updateQuery(field) }
        }

        @objc func updateQuery(_ field: NSSearchField) { parent.text = field.stringValue }
    }
}
