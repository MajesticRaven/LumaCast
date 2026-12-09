import AppKit
import SwiftUI

enum EpisodePlaybackMode {
    case automatic, fromBeginning, original, remux
}

/// AppKit supplies trackpad swipe actions, insertion-point feedback and keyboard focus.
@MainActor
struct QueueTable: NSViewRepresentable {
    @ObservedObject var store: PlayerStore
    var play: (UUID, EpisodePlaybackMode) -> Void
    var locate: ((UUID) -> Void)? = nil
    var metadataViewport: (([UUID], UUID?) -> Void)? = nil
    var scrollMemory: EpisodeScrollMemory? = nil
    var filter = EpisodeFilter()

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let table = QueueNativeTable()
        let column = NSTableColumn(identifier: .init("film"))
        column.resizingMask = .autoresizingMask
        column.minWidth = 80
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .inset
        table.backgroundColor = .clear
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.rowHeight = 46
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.usesAutomaticRowHeights = false
        table.setAccessibilityLabel(L10n.text("Video queue"))
        table.registerForDraggedTypes([Coordinator.dragType, .fileURL])
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        table.setDraggingSourceOperationMask([], forLocal: false)
        let coordinator = context.coordinator
        table.dataSource = coordinator
        table.delegate = coordinator
        table.target = coordinator
        table.doubleAction = #selector(Coordinator.doubleClick(_:))
        table.keyHandler = { [weak coordinator] key in coordinator?.handle(key) ?? false }
        table.menuHandler = { [weak coordinator] row in coordinator?.menu(for: row) }
        scroll.documentView = table
        let emptyLabel = NSTextField(wrappingLabelWithString: L10n.text("No matching episodes"))
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.isHidden = true
        scroll.addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            emptyLabel.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor, constant: -16)
        ])
        coordinator.emptyLabel = emptyLabel
        scroll.contentView.postsBoundsChangedNotifications = true
        coordinator.attach(to: table)
        table.viewportHandler = { [weak coordinator] in coordinator?.scheduleViewportUpdate() }
        coordinator.update(self)
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.update(self)
    }

    static func dismantleNSView(_ view: NSScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDelegate, NSTableViewDataSource {
        static let dragType = NSPasteboard.PasteboardType("local.lumacast.queue-item")
        private weak var table: NSTableView?
        fileprivate weak var emptyLabel: NSTextField?
        private var viewportScheduled = false
        func attach(to table: NSTableView) {
            self.table = table
            NotificationCenter.default.addObserver(self, selector: #selector(windowVisibilityChanged),
                name: NSWindow.didChangeOcclusionStateNotification, object: nil)
            if let clip = table.enclosingScrollView?.contentView {
                NotificationCenter.default.addObserver(self, selector: #selector(clipBoundsChanged),
                    name: NSView.boundsDidChangeNotification, object: clip)
            }
        }
        @objc private func clipBoundsChanged(_ note: Notification) { scheduleViewportUpdate() }
        @objc private func windowVisibilityChanged(_ note: Notification) {
            if let window = note.object as? NSWindow, window === table?.window { scheduleViewportUpdate() }
        }

        fileprivate func scheduleViewportUpdate() {
            guard !viewportScheduled, parent.metadataViewport != nil || parent.scrollMemory != nil else { return }
            viewportScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                viewportScheduled = false
                guard let table else { return }
                rememberViewport()
                guard let callback = parent.metadataViewport else { return }
                let visible = table.visibleRect
                let range = table.rows(in: visible)
                guard table.window?.occlusionState.contains(.visible) == true, !table.isHiddenOrHasHiddenAncestor,
                      visible.height > 1, range.length > 0, entries.indices.contains(range.location) else {
                    callback([], folderID)
                    return
                }
                let end = min(NSMaxRange(range), entries.count)
                callback(entries[range.location..<end].map(\.id), folderID)
            }
        }

        fileprivate func detach() {
            rememberViewport()
            parent.scrollMemory?.flush()
            NotificationCenter.default.removeObserver(self)
            table = nil
            parent.metadataViewport?([], folderID)
        }
        private var parent: QueueTable
        private var entries: [EpisodeFilter.Entry] = []
        private var metadataRevision: Int?

        // Keep identities and indexes rather than retaining a copy-on-write snapshot
        // of the season whenever a single episode receives new metadata.
        private func item(at row: Int) -> QueueItem? {
            guard entries.indices.contains(row) else { return nil }
            let entry = entries[row]
            let items = parent.store.items
            guard items.indices.contains(entry.sourceRow), items[entry.sourceRow].id == entry.id else { return nil }
            return items[entry.sourceRow]
        }

        private var linkedDirectory: LinkedDirectory?
        private var updating = false
        private var revision: Int?
        private var folderID: UUID?
        private var activeID: UUID?
        private var selectedID: UUID?
        private var manuallyManaged: Bool { parent.store.selectedFolder?.directoryURL == nil }
        private var canReorder: Bool { manuallyManaged && !parent.filter.isActive }

        fileprivate struct LinkedDirectory {
            let url: URL
            let path: String
            let canonicalPath: String

            init(_ url: URL) {
                self.url = url
                path = url.path
                canonicalPath = url.resolvingSymlinksInPath().standardizedFileURL.path
            }

            func relativeDirectory(of file: URL) -> String? {
                let directory = file.deletingLastPathComponent()
                let raw = directory.path
                guard raw != path, raw != canonicalPath else { return nil }
                func relative(_ candidate: String, to root: String) -> String? {
                    let prefix = root.hasSuffix("/") ? root : root + "/"
                    guard candidate.hasPrefix(prefix), candidate.count > prefix.count else { return nil }
                    return String(candidate.dropFirst(prefix.count))
                }
                if let result = relative(raw, to: path) ?? relative(raw, to: canonicalPath) { return result }
                let normalized = directory.resolvingSymlinksInPath().standardizedFileURL.path
                return relative(normalized, to: canonicalPath)
            }
        }

        fileprivate struct Row: Equatable {
            let id: UUID
            let title: String
            let filename: String
            let format: String
            let subdirectory: String?
            let seconds: Int?
            let active: Bool
            let watched: Bool

            init(_ item: QueueItem, active: UUID?, directory: LinkedDirectory?) {
                id = item.id
                title = item.title
                filename = item.url.lastPathComponent
                format = item.url.pathExtension.uppercased()
                subdirectory = directory?.relativeDirectory(of: item.url)
                if let value = item.info?.duration ?? item.listDuration, value.isFinite, value > 0, value < 1e9 {
                    seconds = Int(value)
                } else {
                    seconds = nil
                }
                self.active = item.id == active
                watched = item.watched
            }

            var detail: String {
                let fileType = [subdirectory, format].compactMap { $0 }.joined(separator: " · ")
                guard let seconds else { return fileType }
                let time = seconds >= 3600
                    ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
                    : String(format: "%d:%02d", seconds / 60, seconds % 60)
                return fileType.isEmpty ? time : fileType + " · " + time
            }
        }

        init(_ parent: QueueTable) { self.parent = parent }

        func update(_ incoming: QueueTable) {
            let storeChanged = parent.store !== incoming.store
            if storeChanged { revision = nil }
            let switching = revision == nil || folderID != incoming.store.selectedFolderID
            let filterChanged = parent.filter != incoming.filter
            if (switching || filterChanged), revision != nil { rememberViewport() }
            parent = incoming
            folderID = incoming.store.selectedFolderID
            guard let table else { return }
            let selection = incoming.store.selection
            let listChanged = switching || filterChanged || revision != incoming.store.queueDisplayRevision
            let rowsChanged = listChanged || metadataRevision != incoming.store.queueMetadataRevision || activeID != incoming.store.displayedPlaybackID
            guard rowsChanged || selection != selectedID else { return }
            updating = true
            defer { updating = false; scheduleViewportUpdate() }
            if rowsChanged {
                let previousCount = entries.count
                metadataRevision = incoming.store.queueMetadataRevision
                revision = incoming.store.queueDisplayRevision
                activeID = incoming.store.displayedPlaybackID
                let root = incoming.store.selectedFolder?.directoryURL
                if linkedDirectory?.url != root {
                    linkedDirectory = root.map(LinkedDirectory.init)
                }
                if listChanged { entries = incoming.filter.entries(in: incoming.store.items) }
                emptyLabel?.isHidden = !incoming.filter.isActive || !entries.isEmpty
                if incoming.filter.isActive { table.setAccessibilityHelp(L10n.text("Shows episodes matching the filter.")) }
                else { table.setAccessibilityHelp(linkedDirectory == nil ? L10n.text("You can drag and remove videos from the queue.") : L10n.text("The list updates when the folder on your Mac changes.")) }
                if storeChanged || previousCount != entries.count {
                    table.reloadData()
                } else {
                    // AppKit prepares a small band around the viewport. Offscreen rows
                    // read the current snapshot the next time a cell is requested.
                    let range = table.rows(in: table.preparedContentRect.union(table.visibleRect))
                    if range.length > 0 {
                        var changed = IndexSet()
                        for index in range.location..<NSMaxRange(range) where entries.indices.contains(index) {
                            guard let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) as? QueueCell else { continue }
                            guard let item = item(at: index) else { continue }
                            let row = Row(item, active: activeID, directory: linkedDirectory)
                            if row != cell.representedRow || cell.movable != canReorder { changed.insert(index) }
                        }
                        if !changed.isEmpty {
                            table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0))
                        }
                    }
                }
            }
            // Metadata and playback indicators do not affect selection, including a
            // saved row currently hidden by a filter.
            guard listChanged || selection != selectedID else { return }
            selectedID = selection
            let wanted: Int?
            if entries.indices.contains(table.selectedRow), entries[table.selectedRow].id == selection {
                wanted = table.selectedRow
            } else {
                wanted = selection.flatMap { id in entries.firstIndex { $0.id == id } }
            }
            let selectRow = wanted != nil && table.selectedRow != wanted
            if selectRow, let wanted {
                table.selectRowIndexes(IndexSet(integer: wanted), byExtendingSelection: false)
            } else if wanted == nil, table.selectedRow >= 0 {
                table.deselectAll(nil)
            }
            if (switching || filterChanged), let anchor = parent.scrollMemory?.anchor(in: folderID, for: parent.filter), anchor.selection == selection,
               let index = entries.firstIndex(where: { $0.id == anchor.itemID }) {
                (table as? QueueNativeTable)?.restoreScroll(to: index, offset: anchor.offset)
            } else if let wanted, selectRow || switching || filterChanged {
                if let native = table as? QueueNativeTable { native.restoreScroll(to: wanted) }
                else { table.scrollRowToVisible(wanted) }
            } else if (switching || filterChanged), !entries.isEmpty {
                (table as? QueueNativeTable)?.restoreScroll(to: 0, offset: 0)
            }
        }

        fileprivate func rememberViewport() {
            guard let table, table.window != nil, let memory = parent.scrollMemory,
                  (table as? QueueNativeTable)?.hasPendingScroll != true, table.visibleRect.height > 1 else { return }
            let row = table.rows(in: table.visibleRect).location
            guard entries.indices.contains(row) else { return }
            memory.remember(.init(itemID: entries[row].id, offset: table.visibleRect.minY - table.rect(ofRow: row).minY,
                                  selection: selectedID), in: folderID, for: parent.filter)
        }

        func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let item = item(at: row) else { return nil }
            let entry = Row(item, active: activeID, directory: linkedDirectory)
            let cellID = NSUserInterfaceItemIdentifier("queue-entry")
            let cell = tableView.makeView(withIdentifier: cellID, owner: nil) as? QueueCell ?? QueueCell(frame: .zero)
            cell.identifier = cellID
            cell.set(entry, movable: canReorder)
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table else { return }
            let selected = entries.indices.contains(table.selectedRow) ? entries[table.selectedRow].id : nil
            if parent.store.selection != selected { parent.store.selection = selected }
        }

        @objc fileprivate func doubleClick(_ table: NSTableView) {
            guard entries.indices.contains(table.clickedRow) else { return }
            parent.play(entries[table.clickedRow].id, .automatic)
        }

        fileprivate func handle(_ event: NSEvent) -> Bool {
            guard let table, entries.indices.contains(table.selectedRow) else { return false }
            let id = entries[table.selectedRow].id
            switch event.keyCode {
            case 51, 117:
                guard manuallyManaged else { return false }
                parent.store.remove([id]); return true
            case 36, 76:
                parent.play(id, .automatic); return true
            case 126, 125:
                guard canReorder, event.modifierFlags.contains(.option) else { return false }
                move(id, by: event.keyCode == 126 ? -1 : 1)
                return true
            default: return false
            }
        }

        private func move(_ id: UUID, by delta: Int) {
            guard let index = parent.store.items.firstIndex(where: { $0.id == id }),
                  parent.store.items.indices.contains(index + delta) else { return }
            parent.store.selection = id
            parent.store.move(from: IndexSet(integer: index), to: index + delta + (delta > 0 ? 1 : 0))
        }

        func tableView(_ tableView: NSTableView, rowActionsForRow row: Int, edge: NSTableView.RowActionEdge) -> [NSTableViewRowAction] {
            guard manuallyManaged, entries.indices.contains(row) else { return [] }
            let id = entries[row].id
            if edge == .trailing {
                let remove = NSTableViewRowAction(style: .destructive, title: L10n.text("Remove")) { [weak self, weak tableView] _, _ in
                    tableView?.rowActionsVisible = false
                    self?.parent.store.remove([id])
                }
                remove.image = NSImage(systemSymbolName: "trash", accessibilityDescription: L10n.text("Remove from Queue"))
                return [remove]
            }
            guard canReorder else { return [] }
            func action(_ name: String, _ symbol: String, _ delta: Int) -> NSTableViewRowAction {
                let action = NSTableViewRowAction(style: .regular, title: name) { [weak self, weak tableView] _, _ in
                    tableView?.rowActionsVisible = false
                    self?.move(id, by: delta)
                }
                action.image = NSImage(systemSymbolName: symbol, accessibilityDescription: name)
                action.backgroundColor = delta < 0 ? .systemIndigo : .systemBlue
                return action
            }
            var actions: [NSTableViewRowAction] = []
            if row > 0 { actions.append(action(L10n.text("Up"), "arrow.up", -1)) }
            if row + 1 < entries.count { actions.append(action(L10n.text("Down"), "arrow.down", 1)) }
            return actions
        }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard canReorder, entries.indices.contains(row) else { return nil }
            let writer = NSPasteboardItem()
            writer.setString(entries[row].id.uuidString, forType: Self.dragType)
            return writer
        }

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                       proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
            guard manuallyManaged else { return [] }
            let destination = min(max(0, row), entries.count)
            tableView.setDropRow(destination, dropOperation: .above)
            if (info.draggingSource as? NSTableView) === tableView,
               info.draggingPasteboard.availableType(from: [Self.dragType]) != nil { return canReorder ? .move : [] }
            if info.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) { return .copy }
            return []
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                       dropOperation operation: NSTableView.DropOperation) -> Bool {
            guard manuallyManaged else { return false }
            let destination = min(max(row, 0), entries.count)
            if (info.draggingSource as? NSTableView) === tableView {
                let ids = Set((info.draggingPasteboard.pasteboardItems ?? []).compactMap {
                    $0.string(forType: Self.dragType).flatMap(UUID.init(uuidString:))
                })
                return reorder(ids, to: destination)
            }
            let urls = (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
            guard !urls.isEmpty else { return false }
            let anchor = entries.indices.contains(destination) ? entries[destination].id : nil
            parent.store.add(urls, before: anchor)
            return true
        }

        func reorder(_ ids: Set<UUID>, to destination: Int) -> Bool {
            guard canReorder, (0...parent.store.items.count).contains(destination) else { return false }
            let indexes = IndexSet(parent.store.items.indices.filter { ids.contains(parent.store.items[$0].id) })
            guard !indexes.isEmpty else { return false }
            parent.store.move(from: indexes, to: destination)
            return true
        }

        fileprivate func menu(for row: Int) -> NSMenu? {
            guard entries.indices.contains(row) else { return nil }
            let id = entries[row].id
            let menu = NSMenu()
            func add(_ title: String, enabled: Bool = true, _ block: @escaping () -> Void) {
                let action = QueueMenuAction(title: title, block: block)
                action.isEnabled = enabled
                menu.addItem(action)
            }
            menu.autoenablesItems = false
            add(L10n.text("Play on TV")) { [weak self] in self?.parent.play(id, .automatic) }
            add(L10n.text("Play Original")) { [weak self] in self?.parent.play(id, .original) }
            add(L10n.text("Play in Another Format")) { [weak self] in self?.parent.play(id, .remux) }
            guard let watched = item(at: row)?.watched else { return nil }
            add(watched ? L10n.text("Mark as Unwatched") : L10n.text("Mark as Watched")) { [weak self] in
                self?.parent.store.setWatched(!watched, for: id)
            }
            guard manuallyManaged else { return menu }
            let library = parent.store
            let destinations = library.folders.filter { $0.directoryURL == nil && $0.id != library.selectedFolderID }
            if library.selectedFolderID != nil || !destinations.isEmpty {
                let moveMenu = NSMenu()
                if library.selectedFolderID != nil {
                    moveMenu.addItem(QueueMenuAction(title: L10n.text("Main queue")) { library.moveItem(id, toFolder: nil) })
                }
                let byID = Dictionary(uniqueKeysWithValues: library.folders.map { ($0.id, $0) })
                for folder in destinations {
                    var names = [folder.name]
                    var parentID = folder.parentID
                    var seen = Set([folder.id])
                    while let next = parentID, seen.insert(next).inserted, let ancestor = byID[next] {
                        names.append(ancestor.name)
                        parentID = ancestor.parentID
                    }
                    moveMenu.addItem(QueueMenuAction(title: names.reversed().joined(separator: " / ")) {
                        library.moveItem(id, toFolder: folder.id)
                    })
                }
                let destination = NSMenuItem(title: L10n.text("Move to Folder"), action: nil, keyEquivalent: "")
                destination.submenu = moveMenu
                menu.addItem(destination)
            }
            menu.addItem(.separator())
            add(L10n.text("Move Up"), enabled: canReorder && row > 0) { [weak self] in self?.move(id, by: -1) }
            add(L10n.text("Move Down"), enabled: canReorder && row + 1 < entries.count) { [weak self] in self?.move(id, by: 1) }
            if let locate = parent.locate {
                add(L10n.text("Locate File…")) { locate(id) }
            }
            menu.addItem(.separator())
            add(L10n.text("Remove from Queue")) { [weak self] in self?.parent.store.remove([id]) }
            return menu
        }
    }
}

@MainActor
private final class QueueMenuAction: NSMenuItem {
    let block: () -> Void
    init(title: String, block: @escaping () -> Void) {
        self.block = block
        super.init(title: title, action: #selector(trigger), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("Use init(title:block:)") }
    @objc private func trigger() { block() }
}

@MainActor
private final class QueueNativeTable: NSTableView {
    private var pendingScroll: (row: Int, offset: CGFloat?)?
    var hasPendingScroll: Bool { pendingScroll != nil }
    var viewportHandler: (() -> Void)?
    var keyHandler: ((NSEvent) -> Bool)?
    var menuHandler: ((Int) -> NSMenu?)?
    func restoreScroll(to row: Int, offset: CGFloat? = nil) {
        pendingScroll = (row, offset)
        needsLayout = true
        applyPendingScroll()
    }

    override func layout() {
        super.layout()
        applyPendingScroll()
        viewportHandler?()
    }

    private func applyPendingScroll() {
        guard let target = pendingScroll, let clip = enclosingScrollView?.contentView, window != nil,
              clip.bounds.height > 1, target.row < numberOfRows else { return }
        pendingScroll = nil
        if let offset = target.offset {
            scroll(NSPoint(x: clip.bounds.minX, y: rect(ofRow: target.row).minY + offset))
        } else {
            scrollRowToVisible(target.row)
        }
    }

    override func keyDown(with event: NSEvent) {
        if keyHandler?(event) != true { super.keyDown(with: event) }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let index = row(at: convert(event.locationInWindow, from: nil))
        if index >= 0 { selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false) }
        return menuHandler?(index)
    }
}

@MainActor
private final class QueueCell: NSTableCellView {
    private static let episodeImage = NSImage(systemSymbolName: "film", accessibilityDescription: nil)
    private static let playingImage = NSImage(systemSymbolName: "tv.fill", accessibilityDescription: nil)
    private(set) var representedRow: QueueTable.Coordinator.Row?
    private(set) var movable = false
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let status = NSImageView()
    private let watchedMark = NSImageView()
    private let grip = NSImageView()
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateColors() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        name.font = .systemFont(ofSize: 12, weight: .medium)
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        detail.lineBreakMode = .byTruncatingTail
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let text = NSStackView(views: [name, detail])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        text.detachesHiddenViews = false
        watchedMark.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
        watchedMark.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        watchedMark.toolTip = L10n.text("Watched")
        watchedMark.setAccessibilityElement(false)
        grip.image = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: nil)
        grip.toolTip = L10n.text("Drag video")
        let accessories = NSStackView(views: [watchedMark, grip])
        accessories.orientation = .horizontal
        accessories.alignment = .centerY
        accessories.spacing = 7
        accessories.detachesHiddenViews = true
        for view in [status, text, accessories] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            status.widthAnchor.constraint(equalToConstant: 16), status.heightAnchor.constraint(equalToConstant: 16),
            status.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11), status.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.leadingAnchor.constraint(equalTo: status.trailingAnchor, constant: 9), text.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.trailingAnchor.constraint(lessThanOrEqualTo: accessories.leadingAnchor, constant: -6),
            watchedMark.widthAnchor.constraint(equalToConstant: 18), watchedMark.heightAnchor.constraint(equalToConstant: 18),
            grip.widthAnchor.constraint(equalToConstant: 12), grip.heightAnchor.constraint(equalToConstant: 12),
            accessories.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            accessories.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        setAccessibilityElement(true)
    }
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }
    func set(_ row: QueueTable.Coordinator.Row, movable: Bool) {
        representedRow = row
        self.movable = movable
        watchedMark.isHidden = !row.watched
        grip.isHidden = !movable
        name.stringValue = row.title
        let details = row.detail
        detail.stringValue = details
        status.image = row.active ? Self.playingImage : Self.episodeImage
        updateColors()
        toolTip = row.filename
        setAccessibilityLabel(row.title)
        setAccessibilityValue([row.active ? L10n.text("On TV") : nil, row.watched ? L10n.text("Watched") : nil, details]
            .compactMap { $0 }.joined(separator: ". "))
    }

    private func updateColors() {
        let selected = backgroundStyle == .emphasized
        name.textColor = selected ? .alternateSelectedControlTextColor : .labelColor
        detail.textColor = selected ? .alternateSelectedControlTextColor : .secondaryLabelColor
        watchedMark.contentTintColor = selected ? .alternateSelectedControlTextColor : .systemGreen
        status.contentTintColor = selected ? .alternateSelectedControlTextColor
            : (representedRow?.active == true ? .controlAccentColor : .secondaryLabelColor)
        grip.contentTintColor = selected ? .alternateSelectedControlTextColor : .tertiaryLabelColor
    }
}
