import AppKit
import os

// Exercise the real UPnP parser without contacting a TV.
private final class Receiver: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let failed = url.lastPathComponent == "reject"
        let body = failed
            ? "<Fault><errorCode>714</errorCode><errorDescription>Private TV</errorDescription></Fault>"
            : "<PlayResponse/>"
        let response = HTTPURLResponse(url: url, statusCode: failed ? 500 : 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let descriptor = """
        <root><device><deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
        <UDN>private</UDN><friendlyName>Private TV</friendlyName><serviceList><service>
        <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><controlURL>/private/reject</controlURL>
        </service></serviceList></device></root>
        """
        let xml = request.httpMethod == "GET" ? descriptor : "<Envelope><Body>\(body)</Body></Envelope>"
        client?.urlProtocol(self, didLoad: Data(xml.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main
struct LoggingChecks {
    struct Failure: Error { let message: String }

    static func require(_ value: Bool, _ message: String) throws {
        if !value { throw Failure(message: message) }
    }

    @MainActor
    static func main() async {
        do { try await check() }
        catch {
            print("Logging check failed", error)
            exit(1)
        }
    }

    @MainActor
    static func check() async throws {
        let home = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let mode = CommandLine.arguments[2]
        try require(FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path == home.standardizedFileURL.path,
                    "Expected a temporary home")
        let log = RuntimeLog.shared
        log.record("before.start")
        switch mode {
        case "launch":
            let owner = LumaCastDelegate()
            let other = LumaCastDelegate()
            let launch = Notification(name: NSApplication.willFinishLaunchingNotification)
            try require(other.store.persistence.inUseByAnotherInstance, "Missing library lock")
            other.applicationWillFinishLaunching(launch)
            log.record("not.owner")
            owner.applicationWillFinishLaunching(launch)
            owner.applicationWillFinishLaunching(launch)
            await owner.store.restoreTask?.value
            DispatchQueue.concurrentPerform(iterations: 256) { index in
                log.record("test.parallel", code: index, file: "Private/Source.swift", line: 42)
            }
            owner.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            return // Only applicationWillTerminate may drain these records.
        case "callers":
            log.start()
            try await playback(home)
            try await tools()
            try await library(home)
            try await http(home)
        case "recover", "short-write":
            try recover(home, shortWrite: mode == "short-write")
        case "session":
            log.start()
        default:
            throw Failure(message: mode)
        }
        print("errno", log.flush() ?? 0)
        try require(log.flush() == nil, "flush reported a stale error")
    }

    static func recover(_ home: URL, shortWrite: Bool) throws {
        let folder = home.appendingPathComponent("Library/Logs/LumaCast")
        let file = folder.appendingPathComponent("errors.log")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        let before = names.contains("errors.log") ? try Data(contentsOf: file) : nil
        let log = RuntimeLog.shared
        var original = rlimit()
        if shortWrite {
            // Only this disposable process is affected. Even one line exceeds 48 bytes.
            try require(getrlimit(RLIMIT_FSIZE, &original) == 0, "Read file size limit")
            var limited = original
            limited.rlim_cur = 48
            signal(SIGXFSZ, SIG_IGN)
            try require(setrlimit(RLIMIT_FSIZE, &limited) == 0, "Limit file size")
        }
        func checkFailure(_ operation: String) throws {
            let error = log.flush()
            let after = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            try require(after == names, "Failed \(operation) changed directory contents")
            try require((try? Data(contentsOf: file)) == before, "Failed \(operation) changed the previous log")
            try require(error == (shortWrite ? EIO : EACCES), "Unexpected \(operation) errno \(error ?? 0)")
        }
        log.start()
        try checkFailure("session")
        log.record("test.retry", file: "Private/Retry.swift", line: 7)
        try checkFailure("event")
        if shortWrite {
            try require(setrlimit(RLIMIT_FSIZE, &original) == 0, "Restore file size limit")
        } else {
            try require(chmod(folder.path, 0o700) == 0, "Restore directory permissions")
            if before != nil { try require(chmod(file.path, 0o600) == 0, "Restore log permissions") }
        }
        log.record("test.retry", file: "Private/Retry.swift", line: 7)
    }

    @MainActor
    static func playback(_ home: URL) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Receiver.self]
        UPnP.session = URLSession(configuration: config)
        let endpoint = URL(string: "http://127.0.0.1/private")!
        var device = RendererDevice(id: "private", name: "Private TV", model: "Private model",
                                    descriptionURL: endpoint, controlURL: endpoint.appendingPathComponent("reject"))
        let store = PlayerStore(libraryURL: home.appendingPathComponent("playback.json"))
        defer { store.shutdown() }
        let file = home.appendingPathComponent("Private video.mp4")
        try Data("private content".utf8).write(to: file)
        let row = QueueItem(id: UUID(), url: file, info: nil, position: 0, bookmark: nil)
        store.queues[PlayerStore.rootQueue] = [row]
        store.folderForItem[row.id] = PlayerStore.rootQueue
        // This bundle intentionally has a media runner but no ffprobe.
        store.selection = row.id
        store.requestMetadata(for: row.id)
        await store.probes?.value
        try require(store.selectedProbeError?.reason == L10n.text("A video processing component is missing. Reinstall LumaCast."),
                    "Missing media tool was not reported")
        store.device = device
        store.play(row.id)
        await store.commandTail?.value
        try require(store.phase == .failed && store.message == L10n.text("The TV doesn't support this video format."),
                    "Playback did not surface the TV fault")
        do {
            try await UPnP.play(device)
            throw Failure(message: "Accepted a rejected command")
        } catch RendererError.soap(let code, let detail) {
            try require(code == 714 && detail == "Private TV", "Wrong SOAP fault")
            let message = PlayerStore.failureMessage(RendererError.soap(code, detail), fallback: "Private fallback")
            try require(message == L10n.text("The TV doesn't support this video format."), "Changed playback message")
        }
        device.controlURL = endpoint.appendingPathComponent("retry")
        try await UPnP.play(device)
        let unrelated = NSError(domain: "Private", code: -999)
        try require(PlayerStore.failureMessage(unrelated, fallback: "Private fallback") == "Private fallback",
                    "Lost fallback for a non-URL error")
        for error: Error in [CancellationError(), URLError(.cancelled), RendererError.connection(URLError(.cancelled))] {
            _ = PlayerStore.failureMessage(error, fallback: "Private cancel")
        }
    }

    static func tools() async throws {
        let shell = URL(fileURLWithPath: "/bin/sh")
        do {
            _ = try await ToolCommand.run(shell, ["-c", "echo 'Private output: permission denied' >&2; exit 23"])
            throw Failure(message: "Missing tool failure")
        } catch let error as MediaFailure {
            try require(error.localizedDescription == L10n.text("Could not access the file. Choose it again."), "Wrong tool error")
        }
        try require(try await ToolCommand.run(shell, ["-c", "printf ok"]) == Data("ok".utf8), "Tool retry failed")
    }

    @MainActor
    static func library(_ home: URL) async throws {
        let db = home.appendingPathComponent("Private.json")
        let deny = OSAllocatedUnfairLock(initialState: true)
        let store = PlayerStore(libraryURL: db, beforeLibraryWrite: { operation in
            if operation == .primary && deny.withLock({ $0 }) { throw CocoaError(.fileWriteNoPermission) }
        })
        defer { store.shutdown() }
        _ = store.createFolder(named: "Private folder")
        try require(!(await store.flushForQuit()), "Failed save reported success")
        try require(store.libraryWarning == L10n.text("Couldn’t save the library. LumaCast needs write permission.")
                    && !FileManager.default.fileExists(atPath: db.path), "Failed save changed state or warning")
        deny.withLock { $0 = false }
        store.retrySaving()
        try require(await store.flushForQuit(), "Library retry failed")
        let state = try JSONDecoder().decode(LibraryState.self, from: Data(contentsOf: db))
        try require(store.libraryWarning == nil && state.folders?.map(\.name) == ["Private folder"], "Lost edit")
    }

    static func http(_ home: URL) async throws {
        let server = FileServer()
        defer { server.stop() }
        let file = home.appendingPathComponent("Private movie.mp4")
        let bytes = Data("private content".utf8)
        try bytes.write(to: file)
        let url = try await server.publish(file: file, mimeType: "video/mp4", rendererHost: "127.0.0.1")
        try Data().write(to: file)
        let session = URLSession(configuration: .ephemeral)
        do {
            _ = try await session.data(from: url)
            throw Failure(message: "Truncated file streamed successfully")
        } catch let error as URLError {
            try require(error.code == .networkConnectionLost, "Unexpected read failure \(error.code)")
        }
        try bytes.write(to: file)
        try require(try await session.data(from: url).0 == bytes, "Restored stream retry failed")
    }
}
