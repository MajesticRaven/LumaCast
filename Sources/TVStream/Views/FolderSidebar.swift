import AppKit
import SwiftUI

private struct FolderLine: Identifiable {
    let folder: SeriesFolder
    let depth: Int
    let hasChildren: Bool
    let path: String
    var id: UUID { folder.id }

    static func outline(_ folders: [SeriesFolder]) -> [Self] {
        let children = Dictionary(grouping: folders, by: \.parentID)
        var rows: [Self] = []
        func visit(_ parent: UUID?, path: String, depth: Int) {
            for folder in children[parent] ?? [] {
                let full = path.isEmpty ? folder.name : path + " / " + folder.name
                rows.append(Self(folder: folder, depth: depth, hasChildren: children[folder.id] != nil, path: full))
                visit(folder.id, path: full, depth: depth + 1)
            }
        }
        visit(nil, path: "", depth: 0)
        return rows
    }
}

enum FolderAction: String, Identifiable {
    case create, link, rename, remove
    static let linkMenuTitle = L10n.text("Link Folder and Auto-Update…")
    var id: Self { self }
    func title(for folder: SeriesFolder?) -> String {
        switch self {
        case .create: return L10n.text("New Folder")
        case .link: return L10n.text("Link a Folder from Your Mac")
        case .rename: return L10n.text("Rename Folder")
        case .remove:
            let name = folder?.name ?? ""
            return folder?.directoryURL == nil ? L10n.text("Remove “\(name)” from the library?") : L10n.text("Unlink “\(name)”?")
        }
    }

    func buttonTitle(for folder: SeriesFolder?) -> String {
        switch self {
        case .create: return L10n.text("Create")
        case .link: return L10n.text("Link")
        case .rename: return L10n.text("Rename")
        case .remove: return folder?.directoryURL == nil ? L10n.text("Remove from Library") : L10n.text("Unlink Folder")
        }
    }
}

private enum SidebarSelection: Hashable {
    case queue, folder(UUID)

    init(_ id: UUID?) { self = id.map(Self.folder) ?? .queue }
    var folderID: UUID? {
        if case let .folder(id) = self { return id }
        return nil
    }
}

struct FolderSidebar: View {
    let store: PlayerStore
    let edit: (FolderAction, SeriesFolder?) -> Void
    @ViewState private var lines: [FolderLine] = []
    @ViewState private var selectedID: UUID?
    @ViewState private var unavailable: Set<UUID> = []
    @ViewState private var collapsed: Set<UUID> = []
    @ViewState private var relocationQuestion: FolderRelocationQuestion?

    init(store: PlayerStore, edit: @escaping (FolderAction, SeriesFolder?) -> Void) {
        self.store = store
        self.edit = edit
        _selectedID = ViewState(initialValue: store.selectedFolderID)
        _collapsed = ViewState(initialValue: store.collapsedFolderIDs)
    }

    private var visibleLines: [FolderLine] {
        guard !collapsed.isEmpty else { return lines }
        var hiddenBelow: Int?
        return lines.filter { line in
            if let depth = hiddenBelow, line.depth > depth { return false }
            hiddenBelow = collapsed.contains(line.id) ? line.depth : nil
            return true
        }
    }

    private var selection: Binding<SidebarSelection?> {
        Binding(get: { SidebarSelection(selectedID) }, set: {
            if let selected = $0 { store.selectFolder(selected.folderID) }
        })
    }

    var body: some View {
        List(selection: selection) {
            Section(L10n.text("Library")) {
                Label(L10n.text("Main queue"), systemImage: "rectangle.stack")
                    .tag(SidebarSelection.queue)
            }
            Section(L10n.text("Folders")) {
                ForEach(visibleLines) { line in
                    folderRow(line)
                }
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("LumaCast")
        .safeAreaInset(edge: .bottom, alignment: .leading) {
            Menu {
                Button(L10n.text("New Folder…")) { edit(.create, nil) }
                Button(FolderAction.linkMenuTitle) { edit(.link, nil) }
                if let folder = store.selectedFolder {
                    Divider()
                    Button(L10n.text("Rename…")) { edit(.rename, folder) }
                    locateButton(folder)
                    Button(FolderAction.remove.buttonTitle(for: folder) + "…", role: .destructive) { edit(.remove, folder) }
                }
            } label: { Label(L10n.text("Manage folders"), systemImage: "folder.badge.plus") }
                .menuStyle(.borderlessButton).fixedSize()
                .padding(.horizontal, 14).padding(.vertical, 10)
                .accessibilityIdentifier("manage-folders")
        }
        .onReceive(store.$relocationQuestion) { relocationQuestion = $0 }
        .alert(item: $relocationQuestion) { question in
            Alert(title: Text(L10n.text("Change the folder location?")), message: Text(question.message),
                  primaryButton: .destructive(Text(L10n.text("Change Location"))) { store.answerRelocation(question, accept: true) },
                  secondaryButton: .cancel(Text(L10n.text("Cancel"))) { store.answerRelocation(question, accept: false) })
        }
        .onReceive(store.$folders) { lines = FolderLine.outline($0) }
        .onReceive(store.$unavailableFolders) { unavailable = $0 }
        .onReceive(store.$collapsedFolderIDs) { collapsed = $0 }
        .onReceive(store.$selectedFolderID) { id in
            guard id != selectedID else { return }
            selectedID = id
            // Reveal a selection made from another window action or a new folder.
            guard !collapsed.isEmpty, let id, let row = lines.firstIndex(where: { $0.id == id }) else { return }
            var expandedSelection = collapsed
            var depth = lines[row].depth
            for ancestor in lines[..<row].reversed() where ancestor.depth < depth {
                expandedSelection.remove(ancestor.id)
                depth = ancestor.depth
            }
            if collapsed != expandedSelection { store.collapsedFolderIDs = expandedSelection }
        }
    }

    @ViewBuilder
    private func locateButton(_ folder: SeriesFolder) -> some View {
        if let directory = folder.directoryURL {
            Button(L10n.text("Set Folder Location…")) {
                let panel = NSOpenPanel()
                panel.title = L10n.text("Choose the folder for “\(folder.name)”")
                panel.prompt = L10n.text("Choose")
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.directoryURL = directory.deletingLastPathComponent()
                panel.begin { response in
                    if response == .OK, let url = panel.url { store.locateLinkedFolder(folder.id, at: url) }
                }
            }
        }
    }

    private func folderRow(_ line: FolderLine) -> some View {
        HStack(spacing: 5) {
            Label(line.folder.name, systemImage: line.folder.directoryURL == nil ? "folder" : "folder.badge.gearshape")
                .lineLimit(1)
            if unavailable.contains(line.id) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange).accessibilityLabel(L10n.text("Folder unavailable"))
            }
            if line.hasChildren {
                Spacer(minLength: 2)
                Button {
                    if collapsed.contains(line.id) { store.collapsedFolderIDs.remove(line.id) }
                    else { store.collapsedFolderIDs.insert(line.id) }
                } label: {
                    Image(systemName: collapsed.contains(line.id) ? "chevron.right" : "chevron.down")
                        .font(.caption.bold()).frame(width: 18, height: 20)
                }.buttonStyle(.borderless)
                    .accessibilityLabel(collapsed.contains(line.id) ? L10n.text("Expand subfolders") : L10n.text("Collapse subfolders"))
                    .accessibilityValue(line.folder.name)
            }
        }
        .padding(.leading, CGFloat(min(line.depth, 7)) * 12)
        .tag(SidebarSelection.folder(line.id))
        .help(line.folder.directoryURL?.path ?? line.path)
        .contextMenu {
            Button(L10n.text("New Subfolder…")) { edit(.create, line.folder) }
            Button(L10n.text("Link Subfolder from Your Mac…")) { edit(.link, line.folder) }
            Divider()
            Button(L10n.text("Rename…")) { edit(.rename, line.folder) }
            locateButton(line.folder)
            Button(FolderAction.remove.buttonTitle(for: line.folder) + "…", role: .destructive) { edit(.remove, line.folder) }
        }
    }

}

struct FolderEditorRequest: Identifiable {
    let id = UUID()
    let mode: FolderAction
    let folder: SeriesFolder?
}

struct FolderEditor: View {
    let store: PlayerStore
    let request: FolderEditorRequest
    @Environment(\.dismiss) private var dismiss
    @ViewState private var parentID: UUID?
    @ViewState private var text: String
    @ViewState private var error = ""
    @ViewState private var chosenURL: URL?
    private let lines: [FolderLine]

    init(store: PlayerStore, request: FolderEditorRequest) {
        self.store = store
        self.request = request
        let suggested = store.selectedFolder
        let parent = request.folder?.id ?? (suggested?.directoryURL == nil ? suggested?.id : suggested?.parentID)
        _parentID = ViewState(initialValue: parent)
        _text = ViewState(initialValue: request.mode == .rename || request.mode == .remove ? (request.folder?.name ?? "") : "")
        lines = FolderLine.outline(store.folders)
    }

    var body: some View {
        let mode = request.mode
        return VStack(alignment: .leading, spacing: 14) {
            Text(mode.title(for: request.folder)).font(.headline)
            switch mode {
            case .link:
                HStack {
                    TextField(L10n.text("Path to folder on your Mac"), text: Binding(get: { text }, set: {
                        chosenURL = nil
                        text = $0
                        error = ""
                    }))
                    FolderBrowseButton { url in
                        chosenURL = url
                        text = url.path
                        error = ""
                    }.fixedSize()
                }
                Text(L10n.text("The episode list updates when you add or remove videos in this folder or its subfolders.")).font(.callout).foregroundStyle(.secondary)
            case .create, .rename:
                TextField(L10n.text("Folder name"), text: $text)
            case .remove:
                Text(L10n.text("The folder, its subfolders, and their watch history will be removed from the library. Your files will stay on your Mac."))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if mode == .create || mode == .link {
                Picker(L10n.text("Location in LumaCast"), selection: $parentID) {
                    Text(L10n.text("Top level")).tag(nil as UUID?)
                    ForEach(lines) { row in
                        Text(row.path).tag(Optional(row.id))
                    }
                }
            }
            if !error.isEmpty { Text(error).font(.callout).foregroundStyle(Color.red) }
            HStack {
                Spacer()
                Button(L10n.text("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(mode.buttonTitle(for: request.folder),
                       role: mode == .remove ? .destructive : nil) { commit(mode) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(mode != .remove && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(22).frame(width: 430)
    }

    private func commit(_ mode: FolderAction) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch mode {
        case .create:
            guard store.createFolder(named: value, parentID: parentID) != nil else {
                error = L10n.text("Could not create the folder. Check the name and location.")
                return
            }
        case .link:
            let path = (text as NSString).expandingTildeInPath
            guard chosenURL != nil || path.hasPrefix("/") else { error = L10n.text("Enter the full path or use “Browse…” to choose a folder."); return }
            let url = chosenURL ?? URL(fileURLWithPath: path, isDirectory: true)
            guard store.linkFolder(at: url, parentID: parentID) != nil else {
                error = L10n.text("Could not link the folder. Check the path and permissions.")
                return
            }
        case .rename:
            if let targetID = request.folder?.id { store.renameFolder(targetID, to: value) }
        case .remove:
            if let targetID = request.folder?.id { store.deleteFolder(targetID) }
        }
        dismiss()
    }
}
