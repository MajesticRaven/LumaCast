import AppKit
import os

@main
extension Audit {
    private static let sample = URL(fileURLWithPath: CommandLine.arguments[2])

    static func main() async {
        await run {
            let video = try Data(contentsOf: sample)
            try await startup(video)
            try await finder(video)
            try await mixedOpen(video)
            try await delayedOpen(video)
            try await imports()
            try await siblingImports(video)
            try await mixedImports(video)
            try await linkedImports()
            try await linkedFileAccess(video)
            print("PASS LC-10 manual and linked imports, sibling and mixed selection reports, permission changes and replay")
            try await missing(video)
            try await probe(video)
            try await rewriting(video)
        }
    }

    private static func startup(_ video: Data) async throws {
        let db = directory.appendingPathComponent("startup.json")
        let writer = PlayerStore(libraryURL: db)
        let first = try file("saved.mkv", bytes: video)
        let second = try file("early.mkv", bytes: video)
        writer.add([first])
        try await wait("initial library") { writer.items.count == 1 }
        writer.shutdown()
        let store = PlayerStore(libraryURL: db, restoreInBackground: true)
        try require(store.restoring && store.items.isEmpty, "Restore ran synchronously")
        store.openFilesFromFinder([second])
        let other = PlayerStore(libraryURL: db, restoreInBackground: true)
        try require(other.persistence.inUseByAnotherInstance && other.persistence.ownerPID == getpid() &&
                    !other.persistence.canSave, "Second instance stole pending library")
        other.shutdown()
        try await wait("saved and early open") { !store.restoring && store.items.count == 2 }
        try require(store.items.map(\.title) == ["saved", "early"] && store.selectedItem?.title == "early",
                    "Finder request displaced or lost existing rows")
        store.shutdown()
        let pending = PlayerStore(libraryURL: db, restoreInBackground: true)
        let load = pending.restoreTask
        pending.shutdown()
        await load?.value
        try await wait("unlock after early quit") { !pending.persistence.canSave }
        try require(pending.items.isEmpty && pending.monitors.isEmpty, "Late restore applied after quit")
        let last = PlayerStore(libraryURL: db, restoreInBackground: true)
        try require(await last.flushForQuit(), "Quit did not wait for restore")
        try require(last.items.count == 2 && !last.restoring, "Quit saved empty library")
        last.shutdown()
        print("PASS LC-13 pending startup, second owner, early open, early shutdown and awaited restore")
    }

    private static func finder(_ video: Data) async throws {
        let store = PlayerStore(libraryURL: directory.appendingPathComponent("finder.json"))
        defer { store.shutdown() }
        let root = PlayerStore.rootQueue
        let rows = (0..<300).map {
            QueueItem(id: UUID(), url: directory.appendingPathComponent("Film\($0).mp4"), info: nil, position: 0, bookmark: nil)
        }
        store.queues[root] = rows
        for row in rows { store.folderForItem[row.id] = root }
        guard let visible = store.createFolder(named: "Visible"), let other = store.createFolder(named: "Other") else {
            throw Failure("Folder creation")
        }
        let local = QueueItem(id: UUID(), url: rows[299].url, info: nil, position: 0, bookmark: nil)
        store.queues[visible] = [local]
        store.folderForItem[local.id] = visible
        store.selectFolder(visible)
        store.openFilesFromFinder([local.url, rows[1].url])
        await store.finderLookup?.value
        try require(store.selection == local.id && store.selectedFolderID == visible, "Visible copy lost priority")
        store.selectFolder(other)
        store.openFilesFromFinder([local.url])
        await store.finderLookup?.value
        try require(store.selection == rows[299].id && store.selectedFolderID == nil, "Unstable fallback")
        store.openFilesFromFinder([rows[1].url])
        let stale = store.finderLookup
        try require(stale != nil, "Large lookup did not defer")
        store.openFilesFromFinder([rows[2].url, rows[1].url])
        await store.finderLookup?.value
        await stale?.value
        try require(store.selection == rows[2].id, "First file or latest request lost")
        store.openFilesFromFinder([rows[0].url])
        let prior = store.finderLookup
        store.selectFolder(other)
        await prior?.value
        try require(store.selectedFolderID == other, "Stale lookup replaced manual navigation")

        store.selectFolder(nil)
        let original = try file("Before.mkv", bytes: video)
        let renamed = directory.appendingPathComponent("After.mkv")
        store.openFilesFromFinder([original])
        await store.finderLookup?.value
        try await wait("Finder rename fixture") { store.items.last?.info?.duration == 1 }
        guard let id = store.items.last?.id else { throw Failure("Missing rename fixture") }
        store.openFilesFromFinder([original, rows[1].url])
        await store.finderLookup?.value
        try require(store.selection == id, "Original Finder match missing")

        try files.moveItem(at: original, to: renamed)
        store.manualFileMonitor?.refresh(id)
        try await wait("Finder rename") { store.item(id)?.url.standardizedFileURL == renamed.standardizedFileURL }
        store.remember(rows[1].id, in: root)
        // A new Finder event carries a fresh URL without the old file's cached resource values.
        store.openFilesFromFinder([URL(fileURLWithPath: original.path)])
        await store.finderLookup?.value
        try await wait("old path import") { store.imports.isEmpty }
        try require(store.selection == rows[1].id && store.importReport?.missing == ["Before.mkv"],
                    "Finder after rename selected \(store.selectedItem?.title ?? "none"), missing=\(store.importReport?.missing ?? [])")
        store.openFilesFromFinder([renamed])
        await store.finderLookup?.value
        try require(store.selection == id && store.imports.isEmpty, "Finder reimported the renamed file")

        store.remove([id])
        store.openFilesFromFinder([renamed])
        await store.finderLookup?.value
        try await wait("reimport removed Finder row") { store.imports.isEmpty }
        try require(store.item(id) == nil && store.selectedItem?.url.standardizedFileURL == renamed.standardizedFileURL &&
                    store.selection != id && store.items.count == rows.count + 1,
                    "Finder reused a removed row or failed to import its file exactly once")
        print("PASS LC-12 visible duplicate, stable fallback, first file, superseding request, folder change, rename and removal")
    }

    private static func imports() async throws {
        let root = try folder("import")
        let locked = try folder("locked", in: root)
        _ = try file("hidden.mp4", in: locked)
        let video = try file("A.mp4", in: root)
        _ = try file("text.txt", in: root)
        let absent = directory.appendingPathComponent("gone.mp4")
        let store = PlayerStore(libraryURL: directory.appendingPathComponent("import.json"))
        defer { store.shutdown() }
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        let inputs = [root, video, absent]
        store.add(inputs)
        try await wait("partial import") { store.imports.isEmpty }
        guard let report = store.importReport else { throw Failure("Missing import report") }
        try require(store.items.map(\.title) == ["A"] && report.added == 1 && report.duplicates == ["A.mp4"] &&
                    report.missing == ["gone.mp4"] && report.unsupported == ["text.txt"] && report.unreadable == ["locked"],
                    "Wrong import counts: \(report.text)")
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
        try Data([1]).write(to: absent)
        store.add(inputs)
        try await wait("retry import") { store.imports.isEmpty }
        try require(store.items.map(\.title) == ["A", "hidden", "gone"] && store.importReport?.added == 2 &&
                    store.importReport?.duplicates.count == 2 && store.importReport?.unreadable.isEmpty == true,
                    "Retry lost or duplicated files")
        guard let later = store.createFolder(named: "Later") else { throw Failure("Later import edit") }
        store.selectFolder(nil)
        let accepted = store.items.map(\.id)
        for current in [store, nil] {
            let session = current ?? PlayerStore(libraryURL: directory.appendingPathComponent("import.json"))
            session.add(inputs)
            try await wait("replay import") { session.imports.isEmpty }
            try require(session.items.map(\.id) == accepted && session.folders.map(\.id) == [later] &&
                        session.importReport?.added == 0 && session.importReport?.duplicates.count == 4 &&
                        session.importReport?.unsupported == ["text.txt"], "Replay duplicated rows or removed newer folder")
            try require(await session.flushForQuit(), "Import replay save")
            session.shutdown()
        }
        print("Import added 1, duplicate 1, missing 1, unsupported 1, unreadable subtree 1, retry added 2")
    }

    private static func permit(_ url: URL, _ allowed: Bool) throws {
        let mode = url.hasDirectoryPath ? 0o700 : 0o600
        try files.setAttributes([.posixPermissions: allowed ? mode : 0], ofItemAtPath: url.path)
    }

    private static func checkImport(_ store: PlayerStore, _ inputs: [URL], added: Int, duplicates: [String],
                                    unsupported: [String] = [], missing: [String] = [], denied: [String] = []) async throws {
        let before = store.items.map(\.id)
        store.add(inputs)
        try await wait("sibling import") { store.imports.isEmpty }
        guard let report = store.importReport else { throw Failure("No sibling report") }
        try require(report.added == added && store.items.count == before.count + added &&
                    store.items.prefix(before.count).map(\.id) == before &&
                    Set(store.items.map(\.id)).count == store.items.count &&
                    report.duplicates.sorted() == duplicates.sorted() && report.unsupported.sorted() == unsupported.sorted() &&
                    report.missing.sorted() == missing.sorted() && report.unreadable.sorted() == denied.sorted(),
                    "Wrong import counts, paths or retained IDs: \(report.text)")
        try require(report.text.contains(L10n.text("Added \(added) videos.")), "Missing added count: \(report.text)")
        for (label, paths) in [(L10n.text("Duplicates"), duplicates), (L10n.text("Unsupported"), unsupported),
                               (L10n.text("Missing"), missing), (L10n.text("Unreadable"), denied)] where !paths.isEmpty {
            let line = report.text.components(separatedBy: "\n").first { $0.hasPrefix("\(label) (\(paths.count))") }
            try require(paths.allSatisfy { line?.contains($0) == true }, "Incomplete \(label) details: \(report.text)")
        }
    }

    private static func siblingImports(_ video: Data) async throws {
        let root = try folder("Manual shows")
        let names = ["First", "Last"]
        let seasons = try names.map { try folder($0, in: root) }
        let locked = try seasons.map { try folder("Locked", in: $0) }
        let hidden = try locked.map { try file("Inside.mkv", in: $0, bytes: video) }
        let clips = try seasons.map { try file("Clip.mkv", in: $0, bytes: video) }
        let twins = try seasons.map { try file("Twin.mkv", in: $0, bytes: video) }
        let notes = try seasons.map { try file("Notes.txt", in: $0) }
        let absent = seasons.map { $0.appendingPathComponent("Missing.mkv") }
        let ok = try file("OK.mkv", in: root, bytes: video)
        let db = directory.appendingPathComponent("siblings.json")
        let store = PlayerStore(libraryURL: db)
        defer { store.shutdown() }
        func paths(_ file: String) -> [String] { names.map { "\($0)/\(file)" } }
        defer { for url in locked + clips { try? permit(url, true) } }
        for url in locked + clips { try permit(url, false) }
        store.add(twins)
        try await wait("seed same-name destination entries") { store.imports.isEmpty }
        try require(store.items.map(\.url) == twins && store.importReport == nil, "Distinct siblings treated as duplicates")
        let duplicates = paths("Twin.mkv")
        let unsupported = paths("Notes.txt")
        let blocked = paths("Locked")
        try await checkImport(store, [root], added: 1, duplicates: duplicates, unsupported: unsupported,
                              denied: blocked + paths("Clip.mkv"))
        try require(store.items.last?.url.standardizedFileURL == ok.standardizedFileURL, "Wrong readable video")
        let watched = store.items[1].id
        store.setWatched(true, for: watched)

        // Reuse Finder-style URLs with cached resource values across permission changes in both directions.
        func cachedClip(_ season: URL) throws -> URL {
            let entries = try files.contentsOfDirectory(at: season, includingPropertiesForKeys: [.isReadableKey])
            guard let clip = entries.first(where: { $0.lastPathComponent == "Clip.mkv" }) else { throw Failure("No clip") }
            return clip
        }
        let cached = try seasons.map(cachedClip)
        let direct = cached + twins + twins + absent + notes
        try await checkImport(store, direct, added: 0, duplicates: duplicates + duplicates, unsupported: unsupported,
                              missing: paths("Missing.mkv"), denied: paths("Clip.mkv"))
        try permit(clips[0], true)
        try await checkImport(store, direct, added: 1, duplicates: duplicates + duplicates, unsupported: unsupported,
                              missing: paths("Missing.mkv"), denied: ["Last/Clip.mkv"])
        try require(store.items.last?.url.standardizedFileURL == clips[0].standardizedFileURL, "Retry added the wrong sibling")
        let readable = try cachedClip(seasons[0])
        try await checkImport(store, seasons, added: 0, duplicates: duplicates + ["First/Clip.mkv"],
                              unsupported: unsupported, denied: blocked + ["Last/Clip.mkv"])
        try permit(locked[0], true)
        try await checkImport(store, [root], added: 1, duplicates: duplicates + ["First/Clip.mkv", "OK.mkv"],
                              unsupported: unsupported, denied: ["Last/Locked", "Last/Clip.mkv"])
        try require(store.items.last?.url.standardizedFileURL == hidden[0].standardizedFileURL, "Wrong nested repair")
        try permit(clips[0], false)
        try permit(clips[1], true)
        try await checkImport(store, [readable, cached[1]], added: 1, duplicates: [], denied: ["First/Clip.mkv"])
        try require(store.items.last?.url.standardizedFileURL == clips[1].standardizedFileURL &&
                    store.item(watched)?.watched == true, "Permission swap lost history")
        let accepted = store.items.map(\.id)
        try require(await store.flushForQuit(), "Partial manual import save")
        store.shutdown()

        let reopened = PlayerStore(libraryURL: db)
        defer { reopened.shutdown() }
        try require(reopened.items.map(\.id) == accepted && reopened.item(watched)?.watched == true,
                    "Sibling restore lost history")
        try permit(clips[0], true)
        try permit(locked[1], true)
        let existing = duplicates + paths("Clip.mkv") + ["First/Locked/Inside.mkv", "OK.mkv"]
        try await checkImport(reopened, [root], added: 1, duplicates: existing, unsupported: unsupported)
        try require(reopened.items.last?.url.standardizedFileURL == hidden[1].standardizedFileURL,
                    "Reopen did not repair the last subtree")
        try await checkImport(reopened, [root], added: 0, duplicates: existing + ["Last/Locked/Inside.mkv"],
                              unsupported: unsupported)
        reopened.add(notes)
        try require(!reopened.imports.isEmpty, "Expected pending manual import")
        reopened.openFilesFromFinder([twins[1]])
        try await wait("new Finder selection") { reopened.imports.isEmpty }
        try require(reopened.selection == watched && reopened.selectedItem?.watched == true &&
                    reopened.importReport == nil && reopened.message.isEmpty, "Stale import replaced the Finder result")
    }

    private static func mixedImports(_ video: Data) async throws {
        let root = try folder("Mixed selection")
        let a = try folder("A", in: root)
        let b = try folder("B", in: root)
        let ok = try file("OK.mkv", in: a, bytes: video)
        let seasons: [URL] = try [a, b].flatMap { show in
            try ["First", "Last"].map { try folder($0, in: show) }
        }
        let clips = try seasons.map { try file("Clip.mkv", in: $0, bytes: video) }
        let notes = try seasons.map { try file("Notes.txt", in: $0) }
        let absent = seasons.map { $0.appendingPathComponent("Missing.mkv") }
        defer { for url in clips { try? permit(url, true) } }
        for url in clips { try permit(url, false) }

        // A directory entry and a direct selection can both shorten to First/Clip.mkv.
        let inputs: [URL] = [a] + clips.suffix(2) + notes.suffix(2) + absent
        let prefixes = ["A/First/", "A/Last/", "B/First/", "B/Last/"]
        let clipPaths = prefixes.map { $0 + "Clip.mkv" }
        let unsupported = prefixes.map { $0 + "Notes.txt" }
        let missing = prefixes.map { $0 + "Missing.mkv" }
        let db = directory.appendingPathComponent("mixed-selection.json")
        let store = PlayerStore(libraryURL: db)
        defer { store.shutdown() }
        try await checkImport(store, inputs, added: 1, duplicates: [], unsupported: unsupported,
                              missing: missing, denied: clipPaths)
        guard let first = store.items.first, first.url.standardizedFileURL == ok.standardizedFileURL else {
            throw Failure("Mixed selection lost the only readable video")
        }
        store.setWatched(true, for: first.id)
        try permit(clips[0], true)
        try await checkImport(store, inputs, added: 1, duplicates: ["OK.mkv"], unsupported: unsupported,
                              missing: missing, denied: Array(clipPaths.dropFirst()))
        try require(store.items.last?.url.standardizedFileURL == clips[0].standardizedFileURL &&
                    store.item(first.id)?.watched == true, "Mixed retry added the wrong sibling or erased history")
        let accepted = store.items.map(\.id)
        try require(await store.flushForQuit(), "Mixed import save")
        store.shutdown()

        for url in clips.dropFirst() { try permit(url, true) }
        let reopened = PlayerStore(libraryURL: db)
        defer { reopened.shutdown() }
        try require(reopened.items.map(\.id) == accepted && reopened.item(first.id)?.watched == true,
                    "Mixed import lost saved rows or history")
        try await checkImport(reopened, inputs, added: 3, duplicates: ["OK.mkv", "A/First/Clip.mkv"],
                              unsupported: unsupported, missing: missing)
        try require(Set(reopened.items.map { $0.url.standardizedFileURL }) == Set(([ok] + clips).map(\.standardizedFileURL)),
                    "Mixed repair imported the wrong videos")
        try await checkImport(reopened, inputs, added: 0, duplicates: ["OK.mkv"] + clipPaths,
                              unsupported: unsupported, missing: missing)
        // Select B as a directory instead, then retry with the resolved spelling of A's missing paths.
        let folders = [a, b] + absent
        try await checkImport(reopened, folders, added: 0, duplicates: ["A/OK.mkv"] + clipPaths,
                              unsupported: unsupported, missing: missing)
        let resolved = seasons.prefix(2).map { $0.resolvingSymlinksInPath().appendingPathComponent("Missing.mkv") }
        try await checkImport(reopened, [a, b] + resolved + absent.suffix(2), added: 0, duplicates: ["A/OK.mkv"] + clipPaths,
                              unsupported: unsupported, missing: missing)
        try require(reopened.item(first.id)?.watched == true, "Mixed replay erased history")
    }

    private static func missing(_ video: Data) async throws {
        let root = try folder("manual")
        let input = try file("Manual.mkv", in: root, bytes: video)
        let store = PlayerStore(libraryURL: directory.appendingPathComponent("missing.json"))
        defer { store.shutdown() }
        store.add([input])
        try await wait("initial probe") { store.selectedItem?.info?.duration == 1 }
        guard let id = store.selection else { throw Failure("Selection missing") }
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: root.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
        store.manualFileMonitor?.refresh(id)
        try await wait("offline row") { store.item(id)?.availability == .offline }
        try require(store.item(id)?.info == nil && store.selection == id, "Offline video shows stale details")
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        store.manualFileMonitor?.refresh(id)
        try await wait("reconnected probe") { store.item(id)?.availability == .available && store.item(id)?.info != nil }
        try files.removeItem(at: input)
        store.refreshLinkedFolders()
        try await wait("missing row") { store.item(id)?.availability == .missing }
        try require(store.selection == id && store.item(id)?.info == nil && store.item(id)?.listDuration == nil,
                    "Missing video lost Find File target or retained duration")
        let db = directory.appendingPathComponent("missing.json")
        store.item(id)?.position = 0.5
        store.commitResume(for: id)
        try require(await store.flushForQuit(), "Saved missing history")
        let prior = try Data(contentsOf: db)
        let target = directory.appendingPathComponent("Found.mkv")
        store.relink(id, to: target)
        try require(try store.message == L10n.text("Select a video file.") && store.selection == id &&
                    store.item(id)?.availability == .missing && store.item(id)?.url == input &&
                    store.resumeItem(in: nil)?.position == 0.5 && Data(contentsOf: db) == prior, "Bad relink changed history")
        let replacement = try file("Found.mkv", bytes: video)
        store.relink(id, to: replacement)
        try await wait("relinked") { store.selectedItem?.title == "Found" && store.selectedItem?.info?.duration == 1 }
        try require(await store.flushForQuit(), "Save relink")
        store.shutdown()
        let reopened = PlayerStore(libraryURL: db)
        try require(reopened.selection == id && reopened.items.count == 1 && reopened.item(id)?.url == replacement &&
                    reopened.item(id)?.availability == .available && reopened.resumeItem(in: nil)?.position == 0.5,
                    "Relink lost persisted identity or history")
        reopened.shutdown()
        print("PASS LC-09 offline clears details, reconnect restores, missing row remains selectable and relinks")
    }

    private static func probe(_ video: Data) async throws {
        for kind in ["empty", "truncated", "unavailable"] {
            let store = PlayerStore(libraryURL: directory.appendingPathComponent("\(kind).json"))
            defer { store.shutdown() }
            let url = try file("\(kind).mkv", bytes: kind == "empty" ? Data() : video.prefix(30))
            if kind == "unavailable" { try files.removeItem(at: url) }
            let row = QueueItem(id: UUID(), url: url, info: nil, position: 0, bookmark: nil)
            store.queues[PlayerStore.rootQueue] = [row]
            store.folderForItem[row.id] = PlayerStore.rootQueue
            store.selection = row.id
            store.requestMetadata(for: row.id)
            try await wait("selected \(kind) failure") { store.selectedProbeError?.id == row.id }
            try require(store.selectedProbeError?.reason.isEmpty == false && store.phase == .idle, "Probe became playback failure")
            let expected = [
                "empty": L10n.text("The file is empty (0 bytes). Wait for the download to finish or choose another copy."),
                "unavailable": L10n.text("Could not open the video file. Check whether it is available in Finder."),
                "truncated": L10n.text("The video header is missing or damaged. Finish downloading the file or choose another copy.")
            ]
            try require(store.selectedProbeError?.reason == expected[kind], "Wrong \(kind) reason: \(store.selectedProbeError?.reason ?? "none")")
            try video.write(to: url)
            store.requestMetadata(for: row.id)
            try await wait("selected retry") { store.selectedItem?.info?.duration == 1 && store.selectedProbeError == nil }
            let bad = QueueItem(id: UUID(), url: try file("background-\(kind).mkv"), info: nil, position: 0, bookmark: nil)
            store.queues[PlayerStore.rootQueue]?.append(bad)
            store.folderForItem[bad.id] = PlayerStore.rootQueue
            store.selection = bad.id
            store.requestMetadata(for: bad.id)
            let stale = store.probes
            try require(stale != nil, "No stale metadata request")
            store.selection = row.id
            store.requestMetadata(for: row.id)
            await stale?.value
            try require(store.selectedItem?.info?.duration == 1 && store.selectedProbeError == nil, "Stale result overwrote retry")
            store.setMetadataViewport([bad.id], in: nil)
            try await wait("background failure") { store.failedProbeIDs.contains(bad.id) }
            try require(store.selection == row.id && store.selectedProbeError == nil && store.phase == .idle, "Background affected selection")
        }
        print("PASS LC-17 real ffprobe empty, truncated, unavailable and repaired files, background failures isolated")
    }

    private static func rewriting(_ video: Data) async throws {
        for linked in [false, true] {
            let folder = try folder("rewrite-\(linked)")
            let file = try file("Original.mkv", in: folder, bytes: video)
            let store = PlayerStore(libraryURL: directory.appendingPathComponent("rewrite-\(linked).json"))
            defer { store.shutdown() }
            if linked { _ = store.linkFolder(at: folder) } else { store.add([file]) }
            try await wait("metadata before rewrite") { store.selectedItem?.info?.duration == 1 }
            guard let item = store.selectedItem, let stamp = item.modificationStamp else { throw Failure("Missing stamp") }
            item.position = 0.5
            let renamed = folder.appendingPathComponent("Renamed.mkv")
            try files.moveItem(at: file, to: renamed)
            store.refreshLinkedFolders()
            try await wait("rename") { store.item(item.id)?.title == "Renamed" }
            try require(store.item(item.id)?.position == 0.5, "Rename erased history")
            var before = stat(), after = stat()
            try require(stat(renamed.path, &before) == 0, "Cannot stat original")
            let handle = try FileHandle(forWritingTo: renamed)
            try handle.write(contentsOf: Data(repeating: 0, count: video.count))
            try handle.close()
            var times = [before.st_atimespec, before.st_mtimespec]
            try require(utimensat(AT_FDCWD, renamed.path, &times, 0) == 0 && stat(renamed.path, &after) == 0 &&
                        before.st_ino == after.st_ino && before.st_size == after.st_size &&
                        before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec &&
                        before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, "Rewrite changed observed dimensions")
            store.refreshLinkedFolders()
            try await wait("same-size corruption linked=\(linked)") {
                store.item(item.id)?.info == nil && store.selectedProbeError?.id == item.id
            }
            try video.write(to: renamed)
            store.refreshLinkedFolders()
            store.requestMetadata(for: item.id)
            try await wait("repair after rewrite") { store.item(item.id)?.info?.duration == 1 && store.selectedProbeError == nil }
            let legacy = stamp.split(separator: ":").dropFirst().prefix(3).joined(separator: ":")
            try require(!SeriesReconciliation.contentChanged(legacy, stamp), "Legacy stamp falsely invalidated")
        }
        print("PASS LC-16 manual and linked rename history, same inode/size/mtime rewrite invalidates real probe, legacy stamps")
    }
}

extension Audit {
    private static func linkedImports() async throws {
        let root = try folder("access")
        let nested = try folder("partial", in: root)
        _ = try file("A.mp4", in: root)
        _ = try file("B.mp4", in: nested)
        let db = directory.appendingPathComponent("linked-import.json")
        let store = PlayerStore(libraryURL: db)
        defer { store.shutdown() }
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: root.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
        try require(store.linkFolder(at: root) == nil && store.folders.isEmpty && store.monitors.isEmpty &&
                    store.message == L10n.text("The folder is unavailable. Check its path and permissions.") &&
                    !files.fileExists(atPath: db.path), "Rejected link changed library")
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: nested.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: nested.path) }
        guard let id = store.linkFolder(at: root) else { throw Failure("Link retry") }
        try await wait("partial listing") { store.items.map(\.title) == ["A"] }
        try require(store.message.isEmpty && !store.unavailableFolders.contains(id) && store.importReport == nil,
                    "Link retry retained the root error or reported the accessible root as missing")
        try checkListing(store, id, name: "access", videos: 1, denied: ["partial"])
        let accepted = store.items[0].id
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: nested.path)
        store.refreshLinkedFolders()
        try await wait("restored nested listing") { store.items.count == 2 }
        try require(store.items.first?.id == accepted && store.items.map(\.title) == ["A", "B"] &&
                    store.partialListings.isEmpty, "Nested repair replaced accepted row or retained its warning")
        let ids = store.items.map(\.id)
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: nested.path)
        store.refreshLinkedFolder(id)
        try await wait("partial rescan with retained rows") { store.partialListings[id] != nil }
        try checkListing(store, id, name: "access", videos: 1, denied: ["partial"])
        try require(store.items.map(\.id) == ids, "Partial rescan removed previously accepted rows")

        guard let newer = store.createFolder(named: "More") else { throw Failure("Later linked edit") }
        for current in [store, nil] {
            var session = current ?? PlayerStore(libraryURL: db)
            try require(session.linkFolder(at: root) == id && session.items.map(\.id) == ids &&
                        session.folders.map(\.id) == [id, newer] && session.monitors.count == 1, "Duplicate link on replay")
            try await wait("partial listing after replay") { session.partialListings[id] != nil }
            try checkListing(session, id, name: "access", videos: 1, denied: ["partial"])
            if current == nil {
                session = try await twinSubtrees(session, db: db)
                try checkListing(session, id, name: "access", videos: 1, denied: ["partial"])
                session.selectFolder(id)
                try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: nested.path)
                session.refreshLinkedFolder(id)
                try await wait("recovered linked listing") { session.partialListings.isEmpty }
                try require(session.items.map(\.id) == ids && session.message.isEmpty, "Repaired listing duplicated retained rows")
            }
            try require(await session.flushForQuit(), "Link save")
            session.shutdown()
        }
        let recovered = PlayerStore(libraryURL: db)
        defer { recovered.shutdown() }
        try require(recovered.linkFolder(at: root) == id && recovered.items.map(\.id) == ids &&
                    recovered.partialListings.isEmpty && recovered.folders.map(\.id) == [id, newer] &&
                    recovered.monitors.count == 1, "Repaired linked replay changed rows or revived a deleted link")
        print("Linked imports preserve rows, report separate denied subtrees, and clear only repaired or removed warnings")
    }

    private static func twinSubtrees(_ store: PlayerStore, db: URL) async throws -> PlayerStore {
        let other = try folder("Other")
        let denied = try ["Season", "Season2"].map { name in
            let season = try folder(name, in: other)
            let blocked = try folder("partial", in: season)
            _ = try file(name + ".mp4", in: blocked)
            return blocked
        }
        defer { for url in denied { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path) } }
        for url in denied { try files.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path) }
        guard let second = store.linkFolder(at: other) else { throw Failure("Second partial link") }
        try await wait("two independent partial links") { store.partialListings.count == 2 }
        try checkListing(store, second, name: "Other", videos: 0, denied: ["Season/partial", "Season2/partial"])
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied[0].path)
        store.refreshLinkedFolder(second)
        try await wait("repair one of two same-name subtrees") { store.items.map(\.title) == ["Season"] }
        try checkListing(store, second, name: "Other", videos: 1, denied: ["Season2/partial"])
        let accepted = store.items[0].id
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: denied[0].path)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied[1].path)
        store.refreshLinkedFolder(second)
        try await wait("repair the opposite subtree") { store.items.contains { $0.title == "Season2" } }
        try checkListing(store, second, name: "Other", videos: 1, denied: ["Season/partial"])
        let rows = store.items
        try require(rows.count == 2 && rows.first { $0.title == "Season" }?.id == accepted &&
                    Set(rows.map(\.id)).count == 2, "Repair replaced the unavailable sibling")
        try require(await store.flushForQuit(), "Partial sibling save")
        store.shutdown()

        let reopened = PlayerStore(libraryURL: db)
        try require(reopened.linkFolder(at: other) == second, "Sibling replay duplicated link")
        try await wait("both warnings after sibling replay") { reopened.partialListings.count == 2 }
        try checkListing(reopened, second, name: "Other", videos: 1, denied: ["Season/partial"])
        try require(reopened.items.count == rows.count && rows.allSatisfy { row in
            reopened.items.contains { $0.id == row.id && $0.title == row.title }
        }, "Sibling replay lost or reassigned a row")
        reopened.deleteFolder(second)
        try require(reopened.partialListings.count == 1 && reopened.monitors[second] == nil, "Unlink retained stale notice")
        return reopened
    }

    private static func linkedFileAccess(_ video: Data) async throws {
        let root = try folder("Permissions")
        let paths = ["A/Clip.mkv", "B/Clip.mkv", "C.mkv", "D.mkv"]
        _ = try folder("A", in: root)
        _ = try folder("B", in: root)
        let clips = try paths.map { try file($0, in: root, bytes: video) }
        defer { for clip in clips { try? permit(clip, true) } }
        for clip in clips { try permit(clip, false) }
        let db = directory.appendingPathComponent("linked-permissions.json")
        let store = PlayerStore(libraryURL: db)
        defer { store.shutdown() }
        guard let id = store.linkFolder(at: root) else { throw Failure("Readable root rejected") }
        try await wait("denied linked videos") { store.partialListings[id] != nil || !store.items.isEmpty }
        try checkListing(store, id, name: "Permissions", videos: 0, denied: paths)
        try require(store.items.isEmpty && !store.unavailableFolders.contains(id), "Denied files accepted or root offline")
        try permit(clips[3], true)
        try await wait("automatic repair of top-level video", seconds: 15) { store.items.count == 1 }
        try checkListing(store, id, name: "Permissions", videos: 1, denied: Array(paths.prefix(3)))
        let watched = store.items[0].id
        try require(store.items[0].url.standardizedFileURL == clips[3].standardizedFileURL, "Wrong automatic repair")
        store.setWatched(true, for: watched)
        try permit(clips[0], true)
        store.refreshLinkedFolder(id)
        try await wait("repair one linked sibling") { store.items.count == 2 }
        try checkListing(store, id, name: "Permissions", videos: 2, denied: [paths[1], paths[2]])
        guard let first = store.items.first(where: { $0.url.standardizedFileURL == clips[0].standardizedFileURL })?.id else {
            throw Failure("Wrong linked sibling")
        }
        store.setWatched(true, for: first)
        try permit(clips[3], false)
        try permit(clips[0], false)
        store.refreshLinkedFolder(id)
        try await wait("retained denied files") { store.partialListings[id]?.videoCount == 0 }
        try checkListing(store, id, name: "Permissions", videos: 0, denied: paths)
        func checkHistory(_ session: PlayerStore, count: Int) throws {
            try require(session.items.count == count &&
                        session.item(watched)?.url.standardizedFileURL == clips[3].standardizedFileURL &&
                        session.item(first)?.url.standardizedFileURL == clips[0].standardizedFileURL &&
                        session.item(watched)?.watched == true && session.item(first)?.watched == true,
                        "Linked permission change lost or reassigned history")
        }
        try checkHistory(store, count: 2)
        try require(await store.flushForQuit(), "Denied linked video save")
        store.shutdown()
        let reopened = PlayerStore(libraryURL: db)
        defer { reopened.shutdown() }
        try require(reopened.linkFolder(at: root) == id, "Duplicate link after access loss")
        try await wait("denied videos after reopen") { reopened.partialListings[id] != nil }
        try checkListing(reopened, id, name: "Permissions", videos: 0, denied: paths)
        try checkHistory(reopened, count: 2)
        for clip in clips { try permit(clip, true) }
        reopened.refreshLinkedFolder(id)
        try await wait("all linked videos repaired") { reopened.partialListings.isEmpty && reopened.items.count == 4 }
        try checkHistory(reopened, count: 4)
        try require(Set(reopened.items.map(\.url.standardizedFileURL)) == Set(clips.map(\.standardizedFileURL)) &&
                    Set(reopened.items.map(\.id)).count == 4 &&
                    reopened.items.filter(\.watched).count == 2 && reopened.monitors.count == 1,
                    "Linked repair changed unwatched siblings or duplicated files")
    }

    private static func checkListing(_ store: PlayerStore, _ id: UUID, name: String, videos: Int, denied: [String]) throws {
        guard let listing = store.partialListings[id] else { throw Failure("Missing unreadable paths for \(name)") }
        let text = listing.text(for: name)
        try require(listing.videoCount == videos && listing.unreadable == denied && text.contains(name) &&
                    text.contains(L10n.text("\(videos) videos")) && text.contains(L10n.text("Unreadable")) &&
                    text.contains("(\(denied.count))") && denied.allSatisfy { text.contains($0) },
                    "Wrong accessible count or unreadable paths: \(text)")
    }

    private static func mixedOpen(_ video: Data) async throws {
        guard let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
              let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              support.resolvingSymlinksInPath().path == URL(fileURLWithPath: home)
                  .appendingPathComponent("Library/Application Support").resolvingSymlinksInPath().path else {
            throw Failure("Disposable Finder harness required")
        }
        let db = support.appendingPathComponent("LumaCast/queue.json")
        try files.createDirectory(at: db.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sources = try folder("Finder")
        let existing = try (1...257).map { try file("row-\($0).mkv", in: sources, bytes: video) }
        for (rowCount, urlCount) in [(255, 1), (256, 1), (257, 1), (1, 255), (1, 256), (1, 257)] {
            let name = "mixed-\(rowCount)-\(urlCount)"
            let new = try file(name + ".mkv", bytes: video)
            let linked = try folder(name)
            let selected = SeriesFolder(id: UUID(), name: "Original")
            let rows = existing.prefix(rowCount).map {
                SavedItem(folderID: selected.id, id: UUID(), url: $0, bookmark: nil, position: 0, audioIndex: nil,
                          wantsRemux: nil, externalSubtitle: nil, subtitlesEnabled: nil)
            }
            let seed = LibraryState(folders: [selected], selectedFolderID: selected.id, revision: UUID(),
                                    items: rows, selection: rows.first?.id, deviceDescriptionURL: nil, deviceID: nil, autoNext: false)
            let good = try JSONEncoder().encode(seed)
            // Mixed events eventually finish on either path. Observe the selection
            // before yielding to distinguish immediate from deferred lookup.
            let boundary = PlayerStore(libraryURL: try file(name + ".json", bytes: good))
            boundary.selection = nil
            let target = rows[rowCount - 1]
            boundary.openFilesFromFinder(Array(repeating: target.url, count: urlCount))
            let deferred = rowCount > 256 || urlCount > 256
            try require(boundary.selection == (deferred ? nil : target.id), "Unexpected synchronous selection for " + name)
            await boundary.finderLookup?.value
            try require(boundary.selection == target.id && boundary.items.count == rowCount && boundary.imports.isEmpty,
                        "Lookup missed or duplicated an existing file for " + name)
            boundary.shutdown()
            let consent = rowCount == 257
            try good.write(to: db.appendingPathExtension("backup"))
            try (consent ? Data(#"{"items":["bad"]}"#.utf8) : good).write(to: db)
            let app = LumaCastDelegate()
            let store = app.store
            defer { store.shutdown() }
            let event = [new] + Array(repeating: existing[0], count: urlCount - 1) + [linked]
            if urlCount == 1 {
                try require(store.restoring && store.monitors.isEmpty, "Finder launch fixture")
            } else {
                await store.restoreTask?.value
            }
            app.application(NSApplication.shared, open: event)
            if consent {
                try await wait("deferred event") { store.pendingFinderOpen != nil }
                app.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
                try require(store.persistence.recoveryPending && store.monitors.isEmpty && store.items.count == rowCount &&
                            store.folders.count == 1 && store.imports.isEmpty, "Finder mutated preview")
                store.retrySaving(confirmRecovery: true)
            }
            try await wait(name) {
                store.queues[selected.id]?.count == rowCount + 1 && store.selectedFolder?.name == name && store.imports.isEmpty
            }
            try require(await store.flushForQuit(), "Finder save")
            let saved = try JSONDecoder().decode(LibraryState.self, from: Data(contentsOf: db))
            try require(saved.items.count == rowCount + 1 && saved.items.filter { $0.url == new }.count == 1 &&
                        saved.items.allSatisfy { $0.folderID == selected.id } && saved.folders?.count == 2 &&
                        saved.selectedFolderID == store.selectedFolderID && store.monitors.count == 1,
                        "Mixed event lost original destination or final selection")
            if rowCount == 257 {
                store.selectFolder(selected.id)
                store.openFilesFromFinder([new], directories: [linked])
                let pending = store.finderLookup
                store.selectFolder(nil)
                await pending?.value
                try require(pending != nil && store.selectedFolderID == nil, "Explicit navigation lost to pending directory")
            }
        }
        try await partialOpen(video, db: db, known: existing[0])
        print("Mixed Finder events across independent 255/256/257 row and file counts, early open, consent and supersession")
    }

    private static func partialOpen(_ video: Data, db: URL, known: URL) async throws {
        let valid = try file("Valid.mkv", bytes: video)
        let missing = directory.appendingPathComponent("Missing.mkv")
        let notes = try file("Notes.txt")
        let shows = try folder("Shows")
        let denied = try folder("Unreadable", in: shows)
        _ = try file("Visible.mkv", in: shows, bytes: video)
        _ = try file("Nested.mkv", in: denied, bytes: video)
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: denied.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied.path) }
        let root = PlayerStore.rootQueue
        let original = SavedItem(folderID: nil, id: UUID(), url: known, bookmark: nil, position: 0, audioIndex: nil,
                                 wantsRemux: nil, externalSubtitle: nil, subtitlesEnabled: nil)
        let seed = LibraryState(folders: [], selectedFolderID: nil, revision: UUID(), items: [original],
                                selection: original.id, deviceDescriptionURL: nil, deviceID: nil, autoNext: false)
        let good = try JSONEncoder().encode(seed)
        try good.write(to: db)
        try good.write(to: db.appendingPathExtension("backup"))
        let app = LumaCastDelegate()
        let store = app.store
        defer { store.shutdown() }
        app.application(NSApplication.shared, open: [valid, missing, shows])
        try await wait("Finder partial event") {
            store.selectedFolder?.name == "Shows" && store.items.map(\.title) == ["Visible"] &&
            store.queues[root]?.count == 2 && store.imports.isEmpty
        }
        guard let id = store.selectedFolderID, let report = store.importReport else {
            throw Failure("Finder linked Shows but dropped the missing-file report")
        }
        try require(report.added == 1 && report.missing == ["Missing.mkv"] && report.duplicates.isEmpty &&
                    report.unsupported.isEmpty && report.unreadable.isEmpty && report.text.contains("Missing.mkv") &&
                    store.queues[root]?.map(\.url) == [known, valid], "Wrong Finder partial report: \(report.text)")
        try checkListing(store, id, name: "Shows", videos: 1, denied: ["Unreadable"])

        store.selectFolder(nil)
        let next = try file("Next.mkv", bytes: video)
        let batch = [shows, next, next, missing, notes] + Array(repeating: known, count: 253)
        app.application(NSApplication.shared, open: batch)
        try await wait("directory-first Finder event with 257 files") {
            store.selectedFolderID == id && store.queues[root]?.count == 3 && store.imports.isEmpty
        }
        guard let combined = store.importReport else { throw Failure("Missing deferred Finder report") }
        try require(combined.added == 1 && combined.duplicates == ["Next.mkv"] && combined.missing == ["Missing.mkv"] &&
                    combined.unsupported == ["Notes.txt"] && combined.unreadable.isEmpty &&
                    ["Next.mkv", "Missing.mkv", "Notes.txt"].allSatisfy { combined.text.contains($0) },
                    "Wrong deferred Finder report: \(combined.text)")
        try checkListing(store, id, name: "Shows", videos: 1, denied: ["Unreadable"])
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied.path)
        store.refreshLinkedFolder(id)
        try await wait("independent Finder folder repair") { store.items.count == 2 }
        try require(store.partialListings.isEmpty && store.importReport?.text == combined.text &&
                    Set(store.items.map(\.title)) == ["Visible", "Nested"], "Folder repair erased the file report")
        try video.write(to: missing)
        store.openFilesFromFinder([valid, missing, next], directories: [shows])
        try await wait("Finder retry") { store.imports.isEmpty }
        try require(store.importReport == nil && store.selectedFolderID == id && store.monitors.count == 1 &&
                    store.queues[root]?.map(\.url) == [known, valid, next, missing], "Finder retry duplicated or lost files")

        store.openFilesFromFinder([notes], directories: [shows])
        try require(!store.imports.isEmpty, "Missing pending unsupported Finder import")
        store.openFilesFromFinder([valid])
        try await wait("superseded Finder report") { store.imports.isEmpty }
        try require(store.selectedItem?.url == valid && store.importReport == nil && store.message.isEmpty,
                    "Older Finder report replaced newer successful selection")
        store.openFilesFromFinder([notes])
        try await wait("unsupported Finder import") { store.imports.isEmpty }
        try require(store.importReport?.unsupported == ["Notes.txt"] && store.importReport?.added == 0 &&
                    store.message == L10n.text("The selection contains no supported video files."), "Missing unsupported error")
        store.openFilesFromFinder([valid])
        try require(store.importReport == nil && store.message.isEmpty, "Known Finder selection retained an old error")
        let unavailable = directory.appendingPathComponent("Absent", isDirectory: true)
        let linkError = L10n.text("The folder is unavailable. Check its path and permissions.")
        try require(store.linkFolder(at: unavailable) == nil && store.message == linkError, "Missing unrelated link error")
        store.openFilesFromFinder([valid], directories: [shows])
        try require(store.message == linkError && store.importReport == nil, "Mixed Finder open cleared unrelated error")
        guard let later = store.createFolder(named: "Later") else { throw Failure("Finder replay edit") }
        let ids = store.queues[root]?.map(\.id)
        for current in [store, nil] {
            let session = current ?? PlayerStore(libraryURL: db)
            session.openFilesFromFinder([valid, missing, next], directories: [shows])
            try require(session.imports.isEmpty && session.importReport == nil && session.selectedFolderID == id &&
                        session.queues[root]?.map(\.id) == ids && session.folders.map(\.id) == [id, later] &&
                        session.monitors.count == 1, "Finder replay lost an edit, duplicated a row or revived a notice")
            try require(await session.flushForQuit(), "Finder replay save")
            session.shutdown()
        }
    }
}

extension Audit {
    private static func delayedOpen(_ video: Data) async throws {
        for quit in [false, true] {
            let path = try file("delay-\(quit).json", bytes: Data(#"{"items":[],"autoNext":false}"#.utf8))
            let movie = try file("delay-\(quit).mkv", bytes: video)
            let linked = try folder("delay-\(quit)")
            let waiting = OSAllocatedUnfairLock(initialState: false)
            let release = DispatchSemaphore(value: 0)
            let store = PlayerStore(libraryURL: path, restoreInBackground: true) { operation in
                if operation == .migrate {
                    waiting.withLock { $0 = true }
                    if release.wait(timeout: .now() + 5) != .success { throw Failure("Blocked migration") }
                }
            }
            defer { store.shutdown() }
            let restore = store.restoreTask
            try await wait("delayed migration") { waiting.withLock { $0 } }
            store.openFilesFromFinder([movie], directories: [linked])
            try require(store.restoring && store.monitors.isEmpty && store.items.isEmpty && store.imports.isEmpty,
                        "Processing started before delayed restore finished")
            if quit { store.shutdown() }
            release.signal()
            await restore?.value
            if quit {
                try await wait("delayed unlock") { !store.persistence.canSave }
                try require(store.monitors.isEmpty && store.folders.isEmpty && store.queues.isEmpty && store.imports.isEmpty,
                            "Delayed event ran on shutdown")
            } else {
                try require(await store.flushForQuit(), "Delayed mixed import failed")
                try require(store.queues[PlayerStore.rootQueue]?.map(\.url) == [movie] && store.folders.count == 1 &&
                            store.selectedFolder?.name == linked.lastPathComponent, "Dropped delayed import or wrong final selection")
            }
        }
        print("Controlled delayed migration, mixed open before restore and shutdown without late work")
    }
}
