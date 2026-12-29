import Foundation

@MainActor
enum Audit {
    static let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    static let files = FileManager.default

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ text: String) { description = text }
    }

    static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message) }
    }

    static func wait(_ message: String, seconds: Double = 8, until condition: () -> Bool) async throws {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        while !condition() {
            try require(ProcessInfo.processInfo.systemUptime < end, "Timeout: " + message)
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    static func folder(_ name: String, in root: URL? = nil) throws -> URL {
        let url = (root ?? directory).appendingPathComponent(name, isDirectory: true)
        try files.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    static func file(_ name: String, in root: URL? = nil, bytes: Data = Data([1])) throws -> URL {
        let url = (root ?? directory).appendingPathComponent(name)
        try bytes.write(to: url)
        return url
    }

    static func run(_ checks: () async throws -> Void) async {
        do { try await checks() }
        catch {
            FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8))
            exit(1)
        }
    }
}
