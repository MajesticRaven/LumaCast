import Darwin
import Foundation

final class PublishedMovie: @unchecked Sendable {
    let handle: FileHandle
    let length: Int64
    let path: String
    let mime: String
    let etag: String
    let durationMilliseconds: Int64?
    let transportLayout: TransportPacketLayout?
    var supportsTimeSeek: Bool { transportLayout != nil }
    let timeSeekCache = TransportSliceCache()
    private let scopedURL: URL?

    init(file: URL, mimeType: String, duration: TimeInterval?, id: UUID) throws {
        guard file.isFileURL else { throw FileServerError(L10n.text("Select a video file on your Mac.")) }
        let scope = file.startAccessingSecurityScopedResource()
        do {
            // A file may have been replaced since the directory scan. Opening
            // a FIFO in blocking mode could otherwise leave a worker waiting forever.
            let fd = file.withUnsafeFileSystemRepresentation { path in
                path.map { open($0, O_RDONLY | O_CLOEXEC | O_NONBLOCK) } ?? -1
            }
            guard fd >= 0 else {
                let code = errno
                let message: String
                switch code {
                case ENOENT, ENOTDIR: message = L10n.text("File not found. Make sure it's available in Finder.")
                case EACCES, EPERM: message = L10n.text("LumaCast can't access the video. Select the file again.")
                default: message = L10n.text("Couldn't open the video. Make sure the file is available.")
                }
                throw FileServerError(message, underlyingError: NSError(domain: NSPOSIXErrorDomain, code: Int(code)))
            }
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0 else {
                Darwin.close(fd)
                throw FileServerError(L10n.text("Select a video file."))
            }
            handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            length = info.st_size
            scopedURL = scope ? file : nil
        } catch {
            if scope { file.stopAccessingSecurityScopedResource() }
            throw error
        }
        let token = id.uuidString.lowercased()
        let ext = file.pathExtension.lowercased()
        let safeExt = !ext.isEmpty && ext.utf8.count <= 12 && ext.utf8.allSatisfy {
            (48...57).contains($0) || (97...122).contains($0)
        }
        path = "/media/\(token)/video" + (safeExt ? "." + ext : "")
        etag = "\"\(token)\""
        let typeIsSafe = !mimeType.isEmpty && mimeType.utf8.allSatisfy { $0 > 32 && $0 < 127 }
        mime = typeIsSafe ? mimeType : "application/octet-stream"
        if let duration, duration.isFinite, duration > 0, duration < 1_000_000_000 {
            durationMilliseconds = Int64((duration * 1_000).rounded())
        } else { durationMilliseconds = nil }
        transportLayout = (durationMilliseconds ?? 0) > 0 && mime == "video/mp2t"
            ? TransportPacketLayout.detect(in: handle.fileDescriptor, length: length) : nil
    }

    deinit {
        try? handle.close()
        scopedURL?.stopAccessingSecurityScopedResource()
    }

    /// Independent offsets allow a seek request to overlap a read already in progress.
    func read(at offset: Int64, count: Int) throws -> Data {
        guard count > 0, offset >= 0 else { throw FileServerError(L10n.text("Couldn't read the requested part of the video.")) }
        // pread fills the returned bytes. Zero-filling each 256 KiB buffer
        // first adds a redundant pass over every byte of a long movie.
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: MemoryLayout<UInt>.alignment)
        var size: Int
        repeat { size = pread(handle.fileDescriptor, buffer, count, offset) } while size < 0 && errno == EINTR
        guard size > 0 else {
            buffer.deallocate()
            throw FileServerError(L10n.text("Reading the video was interrupted. Make sure the file is available."))
        }
        return Data(bytesNoCopy: buffer, count: size, deallocator: .custom { storage, _ in storage.deallocate() })
    }
}
