import CoreServices
import Foundation

/// One recursive FSEvents subscription per volume-backed series. When the
/// service or volume is unavailable, the monitor falls back to vnode watches.
final class DirectoryEventStream {
    private var stream: FSEventStreamRef?
    private final class Callback {
        let notify: (Set<String>, Bool) -> Void
        let itemPaths: Bool
        init(itemPaths: Bool, notify: @escaping (Set<String>, Bool) -> Void) {
            self.itemPaths = itemPaths
            self.notify = notify
        }
    }

    convenience init?(root: URL, queue: DispatchQueue, onChange: @escaping (Set<String>, Bool) -> Void) {
        let local = try? root.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal
        guard local == true else { return nil }
        self.init(localRoots: [root.path], queue: queue, onChange: onChange)
    }

    init?(localRoots: [String], queue: DispatchQueue, itemPaths: Bool = false, onChange: @escaping (Set<String>, Bool) -> Void) {
        guard !localRoots.isEmpty else { return nil }
        var context = FSEventStreamContext()
        let handler = Callback(itemPaths: itemPaths, notify: onChange)
        context.info = Unmanaged.passUnretained(handler).toOpaque()
        context.retain = { info in
            _ = Unmanaged<Callback>.fromOpaque(info!).retain()
            return info
        }
        context.release = { info in Unmanaged<Callback>.fromOpaque(info!).release() }
        defer { withExtendedLifetime(handler) {} }
        let flags = UInt32(kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagFileEvents)
        guard let stream = FSEventStreamCreate(nil, { _, info, count, rawPaths, flags, _ in
            guard let info else { return }
            let callback = Unmanaged<Callback>.fromOpaque(info).takeUnretainedValue()
            let paths = rawPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            let rescanMask = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged
                | kFSEventStreamEventFlagUnmount | kFSEventStreamEventFlagMount)
            var dirty = Set<String>()
            for index in 0..<count {
                if flags[index] & rescanMask != 0 {
                    callback.notify([], true)
                    return
                }
                let path = String(cString: paths[index])
                if callback.itemPaths { dirty.insert(path) }
                else {
                    dirty.insert((path as NSString).deletingLastPathComponent)
                    if flags[index] & UInt32(kFSEventStreamEventFlagItemIsDir) != 0 { dirty.insert(path) }
                }
            }
            callback.notify(dirty, false)
        }, &context, localRoots as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.25, flags) else { return nil }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
    }

    // Creation, callbacks and teardown are confined to the worker's queue.
    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}
