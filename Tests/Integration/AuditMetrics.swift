import Foundation

@main
extension Audit {
    static func main() async {
        await run {
            try await finder()
            try await launch()
            for count in [100, 1_000] { try await tracks(count) }
            try arrivals()
        }
    }

    private static var now: Double { ProcessInfo.processInfo.systemUptime * 1000 }

    private static func report(_ label: String, _ values: [Double]) {
        let sorted = values.sorted()
        let median = sorted[sorted.count / 2]
        let p95 = sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1]
        print("\(label) n=\(values.count) " + String(format: "median_ms=%.4f p95_ms=%.4f", median, p95))
    }

    private static func rows(_ count: Int, in directory: URL) -> [QueueItem] {
        (0..<count).map { QueueItem(id: UUID(), url: directory.appendingPathComponent("Episode \($0).mp4"),
                                     info: nil, position: 0, bookmark: nil) }
    }

    private static func seed(_ store: PlayerStore, _ rows: [QueueItem], queue: UUID) {
        store.queues[queue] = rows
        for row in rows { store.folderForItem[row.id] = queue }
    }

    private static func finder() async throws {
        for (name, offset) in [("first", 0), ("last", 9_999), ("missing", nil)] {
            let store = PlayerStore(libraryURL: directory.appendingPathComponent("finder-\(name).json"))
            defer { store.shutdown() }
            let items = rows(10_000, in: directory)
            seed(store, items, queue: PlayerStore.rootQueue)
            let row = offset.map { items[$0] }
            let input = row?.url ?? directory.appendingPathComponent("not-present.mp4")
            var calls = [Double](), completed = [Double]()
            for index in -1...21 {
                let start = now
                store.openFilesFromFinder([input])
                let submission = now - start
                #if !BASELINE
                await store.finderLookup?.value
                #endif
                for job in store.imports.values { await job.work.value }
                let completion = now - start
                if index == -1 {
                    print("Finder \(name) cold n=1 " + String(format: "main_ms=%.4f complete_ms=%.4f", submission, completion))
                } else if index > 0 {
                    calls.append(submission)
                    completed.append(completion)
                }
                if let row { try require(store.selection == row.id, "Finder chose a different episode") }
                try require(store.items.count == 10_000, "Failed Finder imports changed the queue")
            }
            report("Finder \(name) main", calls)
            report("Finder \(name) complete", completed)
            if name == "last" {
                store.persist()
                store.persistence.finishWrites()
            }
        }
        print("PASS LC-12 Finder 10000 fresh rows per case, cold then 1 warmup and 21 repeats")
    }

    private static func launch() async throws {
        let local = directory.appendingPathComponent("finder-last.json")
        let bytes = try Data(contentsOf: local)
        for mode in ["local", "delayed", "unavailable"] {
            var calls = [Double](), completed = [Double](), delays = [Double]()
            for index in 0...5 {
                let db = directory.appendingPathComponent("\(mode)-\(index).json")
                switch mode {
                case "local": try bytes.write(to: db)
                case "delayed":
                    var manifest = try JSONDecoder().decode(LibraryState.self, from: bytes)
                    let folder = SeriesFolder(id: UUID(), name: "Slow", directoryURL: directory.appendingPathComponent("Slow"),
                                              bookmark: Data("delay".utf8))
                    manifest.folders = [folder]
                    try JSONEncoder().encode(manifest).write(to: db)
                default: try files.createDirectory(at: db, withIntermediateDirectories: false)
                }
                let start = now
                let heartbeat = Task { @MainActor in now - start }
                #if BASELINE
                let store = PlayerStore(libraryURL: db)
                #else
                let store = PlayerStore(libraryURL: db, restoreInBackground: true)
                #endif
                let call = now - start
                let delay = await heartbeat.value
                #if !BASELINE
                await store.restoreTask?.value
                #endif
                let elapsed = now - start
                if mode == "unavailable" {
                    try require(!store.persistence.canSave, "Wrote to unavailable library")
                } else {
                    try require(store.items.count == 10_000, "Failed to restore \(mode) manifest")
                }
                if mode == "delayed" { try require(elapsed >= 75, "Slow file did not delay restore") }
                store.shutdown()
                if index > 0 { calls.append(call); delays.append(delay); completed.append(elapsed) }
            }
            report("Restore \(mode) main", calls)
            report("Restore \(mode) first main-actor turn", delays)
            report("Restore \(mode) complete", completed)
        }
        print("PASS LC-13 local, 80ms bookmark double, unreadable directory, 1 warmup each")
    }

    private static func tracks(_ count: Int) async throws {
        let store = PlayerStore(libraryURL: directory.appendingPathComponent("tracks-\(count).json"))
        defer { store.shutdown() }
        let items = rows(count + 1, in: try folder("tracks-\(count)"))
        for item in items { try Data([1]).write(to: item.url) }
        MediaTools.sourceHasSubtitles = true
        let queue = PlayerStore.rootQueue
        seed(store, Array(items.dropLast()), queue: queue)
        for mode in ["cold", "repeat", "plus-one", "cancel"] {
            if mode == "plus-one" { seed(store, items, queue: queue) }
            let ids = store.items.map(\.id)
            MediaTools.trackReads = 0
            let start = now
            let work = Task { try await store.commonTracks(in: queue, ids: ids) }
            if mode == "cancel" { work.cancel() }
            do {
                let options = try await work.value
                try require(mode != "cancel" && options.subtitles.count == 1, "Missing shared subtitle")
            } catch is CancellationError {
                try require(mode == "cancel", "Unexpected cancellation")
            }
            let elapsed = now - start
            let reads = MediaTools.trackReads
            #if BASELINE
            let expected = mode == "cancel" ? 0 : ids.count
            #else
            let expected = mode == "cold" ? count : mode == "plus-one" ? 1 : 0
            #endif
            try require(reads == expected, "Unexpected \(mode) reads: \(reads) vs \(expected)")
            print("Common tracks \(count) \(mode) reads=\(reads) " + String(format: "n=1 ms=%.4f", elapsed))
        }
        if count == 1_000 { print("PASS LC-19 cold, repeat, append and pre-cancelled work") }
    }

    private static func arrivals() throws {
        let store = PlayerStore(libraryURL: directory.appendingPathComponent("moves.json"))
        defer { store.shutdown() }
        for index in 0..<100 {
            let folder = SeriesFolder(id: UUID(), name: "Season \(index)", directoryURL: directory.appendingPathComponent("S\(index)"))
            store.folders.append(folder)
            var episodes = rows(100, in: folder.directoryURL!)
            for i in episodes.indices { episodes[i].fileID = "\(index)-\(i)" }
            seed(store, episodes, queue: folder.id)
        }
        let destination = store.folders.last!.id
        for size in [1, 100] {
            var samples = [Double]()
            var additions = rows(size, in: directory)
            for i in additions.indices { additions[i].fileID = "new-\(i)" }
            for index in 0...51 {
                let start = now
                store.watchLinkedArrivals(additions, in: destination)
                let elapsed = now - start
                if index == 0 { print("Linked \(size) first_ms=\(elapsed)") }
                else { samples.append(elapsed) }
                try require(store.linkedMoves.arrivals.isEmpty, "Unrelated arrivals acquired history")
            }
            report("Linked \(size) main", samples)
        }
        print("PASS LC-20 100 roots x 100 rows, unrelated arrivals, first call separated")
    }
}

// The same isolated access double is linked into both optimized builds.
// A synchronous bookmark resolver models a waiting volume without mounting it.
final class FileAccess {
    let url: URL
    init(_ url: URL) { self.url = url }
    static func makeBookmark(_ url: URL) -> Data? { nil }
    static func isInTrash(_ url: URL) -> Bool { false }
    static func canRead(_ url: URL) async -> Bool { FileManager.default.isReadableFile(atPath: url.path) }
    static func resolveBookmark(url: inout URL, bookmark: inout Data?) -> Bool {
        resolvedBookmark(url: &url, bookmark: &bookmark) ?? false
    }
    static func resolvedBookmark(url: inout URL, bookmark: inout Data?) -> Bool? {
        if bookmark == Data("delay".utf8) { Thread.sleep(forTimeInterval: 0.08) }
        return nil
    }
}
