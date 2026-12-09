import AppKit
import SwiftUI

// The table coordinator is tested independently of networking, file probing and playback.
struct QueueItem: Identifiable {
    var id = UUID()
    private let name: String
    static var titleReads = 0
    var title: String {
        Self.titleReads += 1
        return name
    }
    init(title: String, watched: Bool = false) {
        name = title
        self.watched = watched
    }
    let url = URL(fileURLWithPath: "/tmp/episode.mkv")
    var info: TimeInfo?
    var listDuration: Double?
    var watched = false
}
struct TimeInfo { var duration: Double }
struct SeriesFolder {
    let id: UUID
    let name: String
    var parentID: UUID?
    var directoryURL: URL?
}
@MainActor final class PlayerStore: ObservableObject {
    var folders: [SeriesFolder] = []
    var selectedFolderID: UUID?
    var selectedFolder: SeriesFolder? { folders.first { $0.id == selectedFolderID } }
    func moveItem(_ id: UUID, toFolder: UUID?) {}
    var queueMetadataRevision = 0
    var queueDisplayRevision = 0
    @Published var items: [QueueItem] = ["A", "B", "C", "D"].map { QueueItem(title: $0) } {
        didSet { queueDisplayRevision += 1 }
    }
    @Published var selection: UUID?
    @Published var currentID: UUID?
    var displayedPlaybackID: UUID? { currentID }
    func setWatched(_ watched: Bool, for id: UUID) {
        if let i = items.firstIndex(where: { $0.id == id }) { items[i].watched = watched }
    }
    var starts = 0
    func move(from source: IndexSet, to destination: Int) { items.move(fromOffsets: source, toOffset: destination) }
    func remove(_ ids: Set<UUID>) { items.removeAll { ids.contains($0.id) } }
    func playOriginal(_ id: UUID?) { starts += 1 }
    func playRemuxed(_ id: UUID?) { starts += 1 }
    func add(_ urls: [URL], before anchor: UUID? = nil) {}
}

@MainActor private final class ReusingTable: NSTableView {
    var reusableCell: NSView?
    override func makeView(withIdentifier identifier: NSUserInterfaceItemIdentifier, owner: Any?) -> NSView? {
        reusableCell ?? super.makeView(withIdentifier: identifier, owner: owner)
    }
}

@main @MainActor struct QueueChecks {
    static func require(_ condition: @autoclosure () -> Bool, line: UInt = #line) {
        if !condition() {
            FileHandle.standardError.write(Data("FAIL QueueChecks at line \(line)\n".utf8))
            exit(1)
        }
    }

    static func checkWatchedCell() {
        let store = PlayerStore()
        store.items = [QueueItem(title: "Длинное название сериала — серия с большим названием", watched: true), QueueItem(title: "Следующая серия")]
        let watched = store.items[0].id
        let wrapper = QueueTable(store: store, play: { _, _ in })
        let coordinator = wrapper.makeCoordinator()
        let table = ReusingTable()
        coordinator.attach(to: table)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 190, height: 46),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let surface = NSView(frame: window.contentRect(forFrameRect: window.frame))
        window.contentView = surface

        func display(row: Int) -> NSTableCellView {
            coordinator.update(wrapper)
            let cell = coordinator.tableView(table, viewFor: nil, row: row) as! NSTableCellView
            if table.reusableCell == nil {
                table.reusableCell = cell
                surface.addSubview(cell)
                cell.frame = surface.bounds
            }
            require(table.reusableCell === cell)
            cell.layoutSubtreeIfNeeded()
            return cell
        }
        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }

        let cell = display(row: 0)
        let images = descendants(cell).compactMap { $0 as? NSImageView }
        let mark = images.first { $0.toolTip == "Просмотрено" }!
        let grip = images.first { $0.toolTip == "Перетащить видео" }!
        let status = images.first { $0 !== mark && $0 !== grip }!
        let filmImage = status.image
        let title = descendants(cell).compactMap { $0 as? NSTextField }.first { $0.stringValue == store.items[0].title }!
        let detail = descendants(cell).compactMap { $0 as? NSTextField }.first { $0 !== title }!

        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            store.currentID = watched
            _ = display(row: 0)
            require(mark.image != nil && !mark.isHidden && status.image != nil && status.image != filmImage)
            require(cell.accessibilityValue() as? String == "На телевизоре. Просмотрено. MKV")
            require(detail.stringValue == "MKV")
            cell.backgroundStyle = .normal
            require(mark.contentTintColor == .systemGreen)
            cell.backgroundStyle = .emphasized
            require(mark.contentTintColor == .alternateSelectedControlTextColor)
            let badgeRect = cell.convert(mark.bounds, from: mark)
            require(cell.bounds.contains(badgeRect) && badgeRect.width >= 16 && badgeRect.height >= 16)
            require(cell.convert(title.bounds, from: title).maxX < badgeRect.minX)
            require(badgeRect.maxX < cell.convert(grip.bounds, from: grip).minX)

            _ = display(row: 1)
            require(mark.isHidden && status.image == filmImage && cell.accessibilityValue() as? String == "MKV")
            store.currentID = nil
            _ = display(row: 0)
            require(!mark.isHidden && status.image == filmImage && cell.accessibilityValue() as? String == "Просмотрено. MKV")
        }
        let linked = SeriesFolder(id: UUID(), name: "Сериал", directoryURL: URL(fileURLWithPath: "/tmp"))
        store.folders = [linked]
        store.selectedFolderID = linked.id
        _ = display(row: 0)
        require(!mark.isHidden && grip.isHidden)
        store.setWatched(false, for: watched)
        _ = display(row: 0)
        require(mark.isHidden && cell.accessibilityValue() as? String == "MKV")
    }

    static func main() {
        UserDefaults.standard.register(defaults: [InterfaceLanguage.preferenceKey: InterfaceLanguage.russian.rawValue])
        let store = PlayerStore()
        let ids = store.items.map(\.id)
        store.selection = ids[1]
        store.currentID = ids[2]
        let wrapper = QueueTable(store: store, play: { _, _ in store.starts += 1 })
        let coordinator = wrapper.makeCoordinator()
        let table = NSTableView()
        table.addTableColumn(NSTableColumn(identifier: .init("test")))
        table.dataSource = coordinator
        table.delegate = coordinator
        coordinator.attach(to: table)
        coordinator.update(wrapper)
        require(table.selectedRow == 1)
        func actions(_ row: Int, _ edge: NSTableView.RowActionEdge) -> [String] {
            coordinator.tableView(table, rowActionsForRow: row, edge: edge).map(\.title)
        }
        require(actions(0, .leading) == ["Ниже"])
        require(actions(1, .leading) == ["Выше", "Ниже"])
        require(actions(3, .leading) == ["Выше"])
        require(actions(1, .trailing) == ["Удалить"])
        require(coordinator.reorder([ids[1]], to: 4))
        coordinator.update(wrapper)
        require(store.items.map(\.title) == ["A","C","D","B"])
        require(table.selectedRow == 3 && store.currentID == ids[2])
        require(coordinator.reorder([ids[1]], to: 0))
        coordinator.update(wrapper)
        require(store.items.map(\.title) == ["B","A","C","D"])
        require(!coordinator.reorder([UUID()], to: 0))
        require(!coordinator.reorder([ids[0]], to: 100))
        require(store.starts == 0 && table.selectedRow == 0)
        let linked = SeriesFolder(id: UUID(), name: "Series", directoryURL: URL(fileURLWithPath: "/tmp/shows"))
        store.folders = [linked]
        store.selectedFolderID = linked.id
        store.queueDisplayRevision += 1
        coordinator.update(wrapper)
        require(actions(1, .leading).isEmpty && actions(1, .trailing).isEmpty)
        require(coordinator.tableView(table, pasteboardWriterForRow: 1) == nil)
        require(!coordinator.reorder([ids[1]], to: 2))
        checkWatchedCell()
        checkFilterAndViewport()
        print("PASS native queue actions, accessible watched/playing indicators, filtered selection, and restored per-folder search and scroll")
    }

    static func checkFilterAndViewport() {
        let suite = "local.lumacast.queue-tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = EpisodeScrollMemory(defaults: defaults)
        let folder = SeriesFolder(id: UUID(), name: "North")
        let second = SeriesFolder(id: UUID(), name: "South")
        require(!EpisodeFilter(query: "  ").isActive)
        require(EpisodeFilter(query: "  ", unwatchedOnly: true).isActive)
        let store = PlayerStore()
        store.folders = [folder, second]
        store.selectedFolderID = folder.id
        store.items = (1...100).map { QueueItem(title: String(format: "Серия %03d", $0), watched: $0.isMultiple(of: 2)) }
        let selection = store.items[1].id
        store.selection = selection
        store.currentID = selection
        var wrapper = QueueTable(store: store, play: { _, _ in store.starts += 1 }, scrollMemory: memory)
        let coordinator = wrapper.makeCoordinator()
        let table = NSTableView()
        table.addTableColumn(NSTableColumn(identifier: .init("test")))
        table.dataSource = coordinator
        table.delegate = coordinator
        coordinator.attach(to: table)
        coordinator.update(wrapper)
        let filter = EpisodeFilter(query: "СЕРИЯ 02", unwatchedOnly: true)
        memory.setFilter(filter, in: folder.id)
        wrapper.filter = filter
        coordinator.update(wrapper)
        require(table.numberOfRows == 5 && table.selectedRow == -1 && store.selection == selection && store.currentID == selection)
        require(!coordinator.reorder([store.items[20].id], to: 1))
        require((coordinator.tableView(table, viewFor: nil, row: 0)?.accessibilityLabel()) == "Серия 021")
        let membershipRevision = store.queueDisplayRevision
        store.items[20].listDuration = 130
        store.queueDisplayRevision = membershipRevision
        store.queueMetadataRevision += 1
        QueueItem.titleReads = 0
        coordinator.update(wrapper)
        require(QueueItem.titleReads < 10 && table.selectedRow == -1 && table.numberOfRows == 5)
        let updated = coordinator.tableView(table, viewFor: nil, row: 0)
        require(updated?.accessibilityValue() as? String == "MKV · 2:10")
        store.items[20].info = TimeInfo(duration: 135)
        coordinator.update(wrapper)
        let inspected = coordinator.tableView(table, viewFor: nil, row: 0)
        require(inspected?.accessibilityValue() as? String == "MKV · 2:15")
        store.setWatched(true, for: store.items[20].id)
        coordinator.update(wrapper)
        require(table.numberOfRows == 4)
        memory.setFilter(EpisodeFilter(), in: folder.id)
        wrapper.filter = EpisodeFilter()
        coordinator.update(wrapper)
        require(table.numberOfRows == 100 && table.selectedRow == 1 && store.starts == 0)

        func nativeTable(in view: NSView?) -> NSTableView? {
            guard let view else { return nil }
            if let table = view as? NSTableView { return table }
            return view.subviews.lazy.compactMap { nativeTable(in: $0) }.first
        }
        func waitFor(line: UInt = #line, _ test: () -> Bool) {
            let start = ProcessInfo.processInfo.systemUptime
            while !test(), ProcessInfo.processInfo.systemUptime - start < 3 {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            require(test(), line: line)
        }
        func window(for memory: EpisodeScrollMemory) -> NSWindow {
            let list = QueueTable(store: store, play: { _, _ in store.starts += 1 }, scrollMemory: memory)
            let window = NSWindow(contentViewController: NSHostingController(rootView: list.frame(width: 280, height: 300)))
            window.isReleasedWhenClosed = false
            window.setFrame(.init(x: -2000, y: 0, width: 280, height: 320), display: true)
            window.orderBack(nil)
            return window
        }
        let original = window(for: memory)
        waitFor { (nativeTable(in: original.contentView)?.numberOfRows ?? 0) == 100 }
        let originalTable = nativeTable(in: original.contentView)!
        let offset: CGFloat = 7
        let y = originalTable.rect(ofRow: 41).minY + offset
        originalTable.scroll(NSPoint(x: 0, y: y))
        waitFor { memory.anchor(in: folder.id, for: EpisodeFilter())?.itemID == store.items[41].id }
        memory.setFilter(filter, in: second.id)
        memory.flush()
        original.close()
        let restoredMemory = EpisodeScrollMemory(defaults: defaults)
        require(restoredMemory.filter(in: second.id) == filter && !restoredMemory.filter(in: folder.id).isActive)
        let restored = window(for: restoredMemory)
        waitFor { nativeTable(in: restored.contentView).map { abs($0.visibleRect.minY - y) < 1 } == true }
        require(store.selection == selection && store.currentID == selection && store.starts == 0)
        restored.close()
        restoredMemory.discardRemovedFolders([second])
        restoredMemory.flush()
        let pruned = EpisodeScrollMemory(defaults: defaults)
        require(pruned.anchor(in: folder.id, for: EpisodeFilter()) == nil && pruned.filter(in: second.id) == filter)
    }
}
