import Combine
import Foundation

@main
extension Audit {
    private static let deadline = Duration.milliseconds(400)
    private static let initial = ["load A", "play"]
    private static let timedOut = L10n.text("The operation timed out. Try opening the file again.")

    static func main() async {
        await run {
            let name = CommandLine.arguments[2]
            RuntimeLog.shared.start()
            let store = PlayerStore(libraryURL: directory.appendingPathComponent("db.json"))
            defer { store.shutdown() }
            store.add(try ["A", "B", "C"].map { try file($0 + ".mp4") })
            try await wait("three movies") { store.items.count == 3 }
            store.selectDevice(UPnP.receiver)
            let a = store.items[0].id, b = store.items[1].id, c = store.items[2].id
            let active = name == "direct-next" ? b : a
            let commands = active == b ? ["load B", "play"] : initial
            if name != "idle" {
                store.play(active)
                try await playing(store, active, commands)
                if !name.hasPrefix("zero-") {
                    UPnP.actual.position = 17
                    try await wait("active bookmark") { store.confirmedPosition == 17 && store.resumeItem(in: nil)?.position == 17 }
                }
            }
            switch name {
            case "rapid", "reverse":
                try await navigate(name, store, a, b, c)
            case "direct-previous", "direct-next", "refill", "zero-playing", "zero-buffering", "zero-paused":
                let uri = UPnP.actual.uri
                let pending = active == b ? a : b
                try await holdDirectPlay(store, pending, first: pending == a)
                let buffering = name == "refill" || name == "zero-buffering"
                if buffering { UPnP.actual.state = "TRANSITIONING" }
                if name == "zero-paused" { UPnP.actual.state = "PAUSED_PLAYBACK" }
                let expected = name == "zero-paused" ? commands + ["play"] : commands
                await reverse(store, active == b ? 1 : -1)
                try settled(store)
                let position: Double = name.hasPrefix("zero-") ? 0 : 17
                try require(store.currentID == active && store.phase == (buffering ? .buffering : .playing) &&
                            uri != nil && store.hosted?.url == uri && store.hosted?.server.publishedURL == uri &&
                            UPnP.actual.uri == uri && UPnP.actual.state == (buffering ? "TRANSITIONING" : "PLAYING") &&
                            UPnP.actual.position == position && store.confirmedPosition == position &&
                            UPnP.commands == expected, "Reversal disrupted the active stream: \(UPnP.commands)")
                try require(store.canSkip(-1) == (active == b) && store.canSkip(1) && store.item(pending)?.position == 0,
                            "Reversal left stale controls or changed the canceled video's bookmark")
                UPnP.actual.state = "PLAYING"
                UPnP.actual.position = 17
                try await wait("clock after reversal") { store.confirmedPosition == 17 && store.phase == .playing }
                try await playing(store, active, expected)
                try retained(store, active, uri, expected)
            case "zero-paused-failure":
                try await retryPausedReturn(store, a, b)
            case "foreign", "decoder-error", "pending-seek":
                try await verifyReversalGuards(name, store, a, b)
            case "missing", "prepare", "load", "play":
                try await interrupt(name, store, a, b)
            case "silent", "after-interactive", "idle":
                try await timeout(name, store, a, b)
            default:
                try await exclusions(name, store, a, b, c)
            }
            try require(RuntimeLog.shared.flush() == nil, "Playback diagnostics could not be flushed")
            print("PASS \(name)")
        }
    }

    private static func holdDirectPlay(_ store: PlayerStore, _ pending: UUID, first: Bool) async throws {
        let interrupted = store.commandTail
        UPnP.holdNextVerification = true
        store.play(pending)
        // A previous resume may still be waiting for verification before its seek.
        UPnP.heldVerification?.resume()
        await interrupted?.value
        try await wait("direct Play verification") { UPnP.heldVerification != nil }
        try require(store.preparingEpisodeID == pending && !store.canCancelPreparation &&
                    store.canSkip(-1) == !first && store.canSkip(1), "Wrong pending row for direct Play")
    }

    private static func reverse(_ store: PlayerStore, _ direction: Int) async {
        store.skip(direction)
        UPnP.heldVerification?.resume()
        await store.commandTail?.value
        // The active stream may have queued a separate Play to resume a remote pause.
        await store.commandTail?.value
    }

    private static func retryPausedReturn(_ store: PlayerStore, _ a: UUID, _ b: UUID) async throws {
        let uri = UPnP.actual.uri
        try await holdDirectPlay(store, b, first: false)
        UPnP.actual.state = "PAUSED_PLAYBACK"
        UPnP.nextPlayError = CheckError.failure("resume refused")
        await reverse(store, -1)
        try settled(store)
        try require(store.phase == .paused && store.currentID == a && store.hosted?.server.publishedURL == uri &&
                    store.message == L10n.text("Couldn’t complete the command. Check the connection to the TV.") &&
                    UPnP.actual.uri == uri && UPnP.actual.state == "PAUSED_PLAYBACK" && UPnP.actual.position == 0 &&
                    store.item(a)?.position == 0 && store.item(b)?.position == 0 && UPnP.commands == initial + ["play"],
                    "Failed resume changed the paused stream or lost the error")
        store.togglePause()
        try await playing(store, a, initial + ["play", "play"])
        try require(uri != nil && UPnP.actual.uri == uri && store.message.isEmpty, "Retry replaced the paused stream")
    }

    private static func verifyReversalGuards(_ name: String, _ store: PlayerStore, _ a: UUID, _ b: UUID) async throws {
        var commands = initial
        if name == "pending-seek" {
            store.stopPlayback()
            await store.commandTail?.value
            UPnP.didLoad = { _ in UPnP.holdNextVerification = true }
            store.play(a)
            try await wait("before resumed Play") { UPnP.heldVerification != nil }
            UPnP.didLoad = nil
            UPnP.holdNextVerification = true
            UPnP.heldVerification?.resume()
            commands += ["stop", "load A", "play"]
            try await wait("Play completed before bookmark seek") { UPnP.commands == commands && UPnP.heldVerification != nil }
            try require(UPnP.actual.position == 0 && store.item(a)?.position == 17, "Resume already completed")
        }
        try await holdDirectPlay(store, b, first: false)
        if name == "foreign" {
            let other = URL(string: "http://127.0.0.1/other")!
            UPnP.actual.uri = other
            await reverse(store, -1)
            try require(store.requiresTakeover && store.pendingStart?.id == a && UPnP.commands == initial &&
                        UPnP.actual.uri == other, "Reversal bypassed takeover")
            store.confirmTakeover(false)
            try settled(store)
            try require(UPnP.commands == initial && UPnP.actual.uri == other, "Declining takeover changed TV playback")
            return
        }
        if name == "decoder-error" { UPnP.actual.playbackError = true }
        let uri = UPnP.actual.uri
        await reverse(store, -1)
        commands += ["stop", "load A", "play", "seek"]
        try await playing(store, a, commands)
        try require(UPnP.actual.uri != uri && !UPnP.actual.playbackError && UPnP.actual.position == 17 &&
                    store.confirmedPosition == 17 && store.resumeItem(in: nil)?.position == 17,
                    "Reversal kept a failed stream or skipped the saved position")
    }

    private static func settled(_ store: PlayerStore) throws {
        try require(store.phase != .preparing && store.preparingEpisodeID == nil && store.loadingRequest == nil &&
                    store.preparationProgress == nil && !store.canCancelPreparation && !store.requiresTakeover &&
                    store.pendingStart == nil, "Preparation still busy or waiting for consent")
    }

    private static func playing(_ store: PlayerStore, _ id: UUID, _ commands: [String]) async throws {
        try await wait("expected video playing") { store.currentID == id && store.phase == .playing && store.loadingRequest == nil }
        try settled(store)
        try require(store.hosted?.id == id && UPnP.actual.uri == store.hosted?.url && UPnP.actual.state == "PLAYING" &&
                    UPnP.commands == commands, "Wrong stream or duplicate TV commands: \(UPnP.commands)")
    }

    private static func retained(_ store: PlayerStore, _ id: UUID, _ uri: URL?, _ commands: [String]) throws {
        try require(uri != nil && store.currentID == id && store.hosted?.id == id && store.hosted?.url == uri &&
                    store.hosted?.server.publishedURL == uri && UPnP.actual.uri == uri && UPnP.actual.state == "PLAYING" &&
                    UPnP.actual.position == 17 && store.confirmedPosition == 17 && store.resumeItem(in: nil)?.id == id &&
                    store.resumeItem(in: nil)?.position == 17 && UPnP.commands == commands, "Lost active stream or its bookmark")
    }

    private static func navigate(_ name: String, _ store: PlayerStore, _ a: UUID, _ b: UUID, _ c: UUID) async throws {
        try require(!store.canSkip(-1) && store.canSkip(1), "First row limits")
        MediaTools.delaySubtitlePreparation = true
        store.skip(1)
        try await wait("B preparing") { MediaTools.subtitleRequests.count == 2 }
        try require(store.preparingEpisodeID == b && store.canSkip(-1) && store.canSkip(1), "B must have two neighbors")
        store.play(b)
        if name == "reverse" {
            store.skip(-1)
            try require(!store.canSkip(-1) && store.canSkip(1), "Reversing to A did not restore first-row limits")
            store.skip(-1)
            MediaTools.delaySubtitlePreparation = false
            try await playing(store, a, initial)
            try require(store.confirmedPosition == 17, "Reverse restarted A")
            return
        }
        try require(store.createFolder(named: "Elsewhere") != nil && store.items.isEmpty, "Could not switch visible queue")
        store.skip(1)
        try require(store.preparingEpisodeID == c && store.canSkip(-1) && !store.canSkip(1), "C must end the original queue")
        store.skip(1)
        try await wait("C preparing") { MediaTools.subtitleRequests.count == 3 }
        store.play(c)
        MediaTools.delaySubtitlePreparation = false
        try await playing(store, c, initial + ["stop", "load C", "play"])
        try require(MediaTools.subtitleRequests.count == 3 && store.items.isEmpty, "Repeated Play restarted work or replaced visible queue")
    }

    private static func interrupt(_ name: String, _ store: PlayerStore, _ a: UUID, _ b: UUID) async throws {
        let uri = UPnP.actual.uri
        if name == "prepare" { MediaTools.preparationFailure = CancellationError() }
        if name == "load" { UPnP.nextLoadError = CancellationError() }
        if name == "play" { UPnP.nextPlayError = CancellationError() }
        store.skip(1)
        // Simulate a stale lookup between the synchronous request and the first async source read.
        if name == "missing" { store.folderForItem[b] = nil }
        await store.commandTail?.value
        if name == "missing" { store.folderForItem[b] = PlayerStore.rootQueue }
        MediaTools.preparationFailure = nil
        try settled(store)
        try require(store.message == L10n.text("Couldn’t start the video. Try again.") &&
                    store.item(a)?.position == 17 && store.item(b)?.position == 0, "Wrong interruption message or bookmarks")
        var commands = initial + ["stop"]
        if name == "load" || name == "play" {
            commands += name == "load" ? ["load B"] : ["load B", "play"]
            try require(store.phase == .failed && store.hosted == nil && UPnP.actual.state == "STOPPED" &&
                        UPnP.commands == commands, "Partially switched stream still active")
            store.play(b)
        } else {
            try retained(store, a, uri, initial)
            store.skip(1)
        }
        try await playing(store, b, commands + ["load B", "play"])
    }

    private static func beginInteractiveSkip(_ store: PlayerStore) async throws {
        MediaTools.audioByFilename["B.mp4"] = [MediaTrack(index: 1, language: "en", title: "Main", codec: "dts")]
        MediaTools.delaySubtitlePreparation = true
        store.skip(1)
        try await wait("interactive B") { store.canCancelPreparation && MediaTools.subtitleRequests.count == 2 }
        try await Task.sleep(for: deadline + .milliseconds(100))
        try require(store.phase == .preparing && store.canCancelPreparation && UPnP.commands == initial,
                    "Timed out while interactive preparation was still available")
    }

    private static func timeout(_ name: String, _ store: PlayerStore, _ a: UUID, _ b: UUID) async throws {
        let uri = UPnP.actual.uri
        try require(store.skipPreparationTimeout == .seconds(90), "Production skip deadline changed")
        store.skipPreparationTimeout = deadline
        var started = ContinuousClock.now
        if name == "silent" {
            UPnP.holdNextVerification = true
            store.skip(1)
        } else {
            if name == "idle" {
                store.remember(a, in: PlayerStore.rootQueue)
                MediaTools.delaySubtitlePreparation = true
                store.skip(1)
                try await wait("B source before first ever Load") { MediaTools.subtitleRequests.count == 1 }
            } else {
                try await beginInteractiveSkip(store)
                started = .now
            }
            UPnP.holdNextVerification = true
            MediaTools.delaySubtitlePreparation = false
        }
        try await wait("stalled verification") { UPnP.heldVerification != nil }
        var finished: ContinuousClock.Instant?
        let observation = store.$phase.first { $0 != .preparing }.sink { _ in finished = .now }
        defer { observation.cancel() }
        try await Task.sleep(until: started + .milliseconds(300), clock: .continuous)
        try require(store.phase == .preparing && store.preparingEpisodeID == b && !store.canCancelPreparation &&
                    store.message != timedOut, "Expired before the deadline")
        try await wait("deadline releases busy state", seconds: 1) { store.phase != .preparing }
        guard let finished else { throw Failure("No phase change at expiry") }
        try require(finished - started >= deadline, "Timer fired early")
        try settled(store)
        try require(store.message == timedOut, "Incorrect timeout message")
        if name == "idle" {
            try require(store.phase == .idle && store.currentID == nil && store.hosted == nil &&
                        UPnP.commands.isEmpty && UPnP.actual.uri == nil, "Idle timeout published a stream")
            store.play(b)
        } else {
            try require(store.phase == .playing && store.canSkip(1), "Timeout did not restore active controls")
            try retained(store, a, uri, initial)
            store.skip(1)
        }
        try require(store.preparingEpisodeID == b, "Timed-out request blocked retry")
        UPnP.heldVerification?.resume()
        try await playing(store, b, (name == "idle" ? [] : initial + ["stop"]) + ["load B", "play"])
        try require(store.message.isEmpty, "Late timeout replaced successful retry")
    }

    private static func exclusions(_ name: String, _ store: PlayerStore, _ a: UUID, _ b: UUID, _ c: UUID) async throws {
        let uri = UPnP.actual.uri
        store.skipPreparationTimeout = deadline
        if name == "cancel" {
            try await beginInteractiveSkip(store)
            store.cancelPreparation()
            MediaTools.delaySubtitlePreparation = false
            await store.commandTail?.value
            try settled(store)
            try retained(store, a, uri, initial)
            try require(store.message == L10n.text("Preparation was canceled."), "Canceled preparation reported as an error")
            return
        }
        if name == "takeover" {
            let other = URL(string: "http://127.0.0.1/other")!
            UPnP.actual.uri = other
            store.skip(1)
            await store.commandTail?.value
            try await Task.sleep(for: deadline + .milliseconds(100))
            try require(store.requiresTakeover && store.pendingStart?.id == b && store.phase == .paused &&
                        store.message == L10n.text("A different video is open on the TV.") && !store.canSkip(1) &&
                        UPnP.actual.uri == other && UPnP.commands == initial, "Takeover was lost or bypassed")
            store.confirmTakeover(false)
            try settled(store)
            try require(UPnP.actual.uri == other && UPnP.commands == initial, "Declining takeover changed TV playback")
            return
        }
        if name == "switched" {
            UPnP.didLoad = { _ in UPnP.holdNextVerification = true }
        } else {
            UPnP.holdNextVerification = true
        }
        store.skip(1)
        try await wait("held receiver check") { UPnP.heldVerification != nil }
        switch name {
        case "before":
            try await Task.sleep(for: .milliseconds(300))
            try require(store.preparingEpisodeID == b, "Early timeout before successful verification")
            UPnP.heldVerification?.resume()
            try await playing(store, b, initial + ["stop", "load B", "play"])
            try await Task.sleep(for: .milliseconds(200))
            try require(store.phase == .playing && store.message.isEmpty &&
                        UPnP.commands == initial + ["stop", "load B", "play"], "Deadline survived successful switch")
            return
        case "stop": store.stopPlayback()
        case "superseded":
            store.skipPreparationTimeout = .seconds(3)
            store.skip(1)
        case "switched": break
        default: throw Failure("Unknown case \(name)")
        }
        try await Task.sleep(for: deadline + .milliseconds(100))
        if name == "superseded" {
            try require(store.preparingEpisodeID == c && store.message != timedOut, "B deadline canceled C")
        }
        UPnP.heldVerification?.resume()
        if name == "stop" {
            await store.commandTail?.value
            try settled(store)
            try require(store.phase == .idle && store.currentID == nil && store.hosted == nil &&
                        store.message == L10n.text("Playback stopped.") && UPnP.commands == initial + ["stop"] &&
                        UPnP.actual.state == "STOPPED" && store.item(a)?.position == 17, "Stopped skip wrote late or lost position")
        } else if name == "superseded" {
            try await playing(store, c, initial + ["stop", "load C", "play"])
        } else {
            try await playing(store, b, initial + ["stop", "load B", "play"])
        }
    }
}
