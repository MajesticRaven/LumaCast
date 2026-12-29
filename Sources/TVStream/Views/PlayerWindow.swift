import SwiftUI
import UniformTypeIdentifiers

// Select the SwiftUI property wrapper explicitly across SDK versions.
typealias ViewState<Value> = SwiftUI.State<Value>

private struct ImportNotices: View {
    @ObservedObject var store: PlayerStore

    var body: some View {
        if store.importReport != nil || !store.partialListings.isEmpty {
            ViewThatFits(in: .vertical) {
                notices.fixedSize(horizontal: false, vertical: true)
                ScrollView { notices }
            }
            .frame(maxHeight: 120)
            .fixedSize(horizontal: false, vertical: true)
            .background(Color(nsColor: .windowBackgroundColor))
            Divider()
        }
    }

    private var notices: some View {
        VStack(spacing: 8) {
            if let report = store.importReport {
                HStack {
                    Text(report.text).textSelection(.enabled)
                    Spacer()
                    Button(L10n.text("Dismiss")) { store.importReport = nil }
                }
            }
            if !store.partialListings.isEmpty {
                ForEach(store.folders) { folder in
                    if let listing = store.partialListings[folder.id] {
                        HStack {
                            Text(listing.text(for: folder.name)).textSelection(.enabled)
                            Spacer()
                            Button(L10n.text("Retry")) { store.refreshLinkedFolder(folder.id) }
                        }
                    }
                }
            }
        }
        .padding(10)
    }
}

struct PlayerWindow: View {
    let store: PlayerStore
    @ViewState private var devicePicker = false
    private enum PlaybackIntent {
        case episode(UUID, EpisodePlaybackMode)
        case resume(folderID: UUID?, episodeID: UUID)
    }

    @ViewState private var pendingPlay: PlaybackIntent?
    @ViewState private var receiverName: String?
    @ViewState private var needsTakeover = false
    @ViewState private var dropTarget = false
    @ViewState private var savedColumns: String
    @ViewState private var folderEditor: FolderEditorRequest?

    init(store: PlayerStore) {
        self.store = store
        _savedColumns = ViewState(initialValue: store.libraryColumnVisibility)
    }

    private var columns: Binding<NavigationSplitViewVisibility> {
        Binding(get: {
            switch savedColumns {
            case "detail": return .detailOnly
            case "double": return .doubleColumn
            default: return .all
            }
        }, set: { value in
            let next: String
            if value == .detailOnly { next = "detail" }
            else if value == .doubleColumn { next = "double" }
            else { next = "all" }
            if next != store.libraryColumnVisibility { store.libraryColumnVisibility = next }
        })
    }

    var body: some View {
        VStack(spacing: 0) {
            ImportNotices(store: store)
            player
        }
        .frame(minWidth: 855, minHeight: 510)
    }

    private var player: some View {
        NavigationSplitView(columnVisibility: columns) {
            FolderSidebar(store: store) { folderEditor = FolderEditorRequest(mode: $0, folder: $1) }
                .navigationSplitViewColumnWidth(min: 164, ideal: 204, max: 340)
        } content: {
            EpisodeList(store: store, play: play) { folderID, episodeID in
                requestPlayback(.resume(folderID: folderID, episodeID: episodeID))
            }
                .navigationSplitViewColumnWidth(min: 210, ideal: 275, max: 480)
        } detail: {
            VStack(spacing: 0) {
                EpisodeDetails(store: store, play: play)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onDrop(of: [UTType.fileURL.identifier], isTargeted: $dropTarget) { importDrop($0, into: store) }
                    .overlay {
                        if dropTarget, store.selectedFolder?.directoryURL == nil {
                            RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 2)
                                .padding(5).allowsHitTesting(false)
                        }
                    }
                TransportBar(store: store, showDevices: showDevices)
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    SettingsLink {
                        Label(L10n.text("Settings"), systemImage: "gearshape")
                    }
                    .help(L10n.text("LumaCast settings (⌘,)"))
                    .accessibilityLabel(L10n.text("LumaCast settings"))
                    .accessibilityIdentifier("open-app-settings")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { showDevices(nil) } label: {
                        Label(receiverName ?? L10n.text("Choose a TV"), systemImage: "play.tv")
                    }
                    .help(receiverName == nil ? L10n.text("Choose a TV") : L10n.text("Switch TV"))
                    .accessibilityLabel(receiverName == nil ? L10n.text("Choose a TV") : L10n.text("Switch TV"))
                    .accessibilityValue(receiverName ?? "")
                    .popover(isPresented: $devicePicker) {
                        DevicePicker(store: store, devicePicker: $devicePicker, chooseDevice: selectDevice)
                    }
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onReceive(store.$libraryColumnVisibility) { savedColumns = $0 }
        .onReceive(store.$device) { receiverName = $0?.name }
        .onReceive(store.$requiresTakeover) { needsTakeover = $0 }
        .onReceive(NotificationCenter.default.publisher(for: .lumaCastChooseDevice)) {
            showDevices($0.object as? UUID)
        }
        .onReceive(NotificationCenter.default.publisher(for: .lumaCastLinkFolder)) { _ in
            folderEditor = FolderEditorRequest(mode: .link, folder: nil)
        }
        .onReceive(NotificationCenter.default.publisher(for: .lumaCastNewFolder)) { _ in
            folderEditor = FolderEditorRequest(mode: .create, folder: nil)
        }
        .sheet(item: $folderEditor) { FolderEditor(store: store, request: $0) }
        .alert(L10n.text("Play the selected video on the TV?"), isPresented: $needsTakeover) {
            Button(L10n.text("Cancel"), role: .cancel) { store.confirmTakeover(false) }
            Button(L10n.text("Switch")) { store.confirmTakeover(true) }
        } message: {
            Text(L10n.text("Current playback on the TV will stop."))
        }
    }

    private func play(_ id: UUID, mode: EpisodePlaybackMode) {
        requestPlayback(.episode(id, mode))
    }

    private func requestPlayback(_ intent: PlaybackIntent) {
        if case .resume(let folderID?, let episodeID) = intent, store.folderUnavailable(folderID) {
            store.resumePlayback(in: folderID, episodeID: episodeID)
            return
        }
        guard store.device != nil else {
            pendingPlay = intent
            devicePicker = true
            return
        }
        switch intent {
        case .episode(let id, .automatic): store.play(id)
        case .episode(let id, .fromBeginning): store.playFromBeginning(id)
        case .episode(let id, .original): store.playOriginal(id)
        case .episode(let id, .remux): store.playRemuxed(id)
        case .resume(let folderID, let episodeID):
            store.resumePlayback(in: folderID, episodeID: episodeID)
        }
    }

    private func showDevices(_ id: UUID?) {
        pendingPlay = id.map { .episode($0, .automatic) }
        devicePicker = true
    }

    private func selectDevice(_ device: RendererDevice) {
        store.selectDevice(device)
        devicePicker = false
        if let intent = pendingPlay { requestPlayback(intent) }
        pendingPlay = nil
    }
}
