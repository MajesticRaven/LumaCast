import Darwin
import Foundation

/// Local APFS and HFS+ can resolve a directory's persistent file ID after a rename.
/// A missing pathname alone is also consistent with an unmount or a permission change.
struct LinkedRootIdentity: Codable, Equatable, Sendable {
    let volumeUUID: String
    let inode: UInt64
    let birthSeconds: Int
    let birthNanoseconds: Int

    init?(at url: URL) {
        var entry = stat()
        guard stat(url.path, &entry) == 0, entry.st_mode & S_IFMT == S_IFDIR,
              let volume = Self.localVolume(at: url) else { return nil }
        var fsid = volume.fsid
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        var resolved = stat()
        guard fsgetpath(&path, path.count, &fsid, UInt64(entry.st_ino)) > 0,
              stat(path, &resolved) == 0, resolved.st_dev == entry.st_dev, resolved.st_ino == entry.st_ino else { return nil }
        volumeUUID = volume.uuid
        inode = UInt64(entry.st_ino)
        birthSeconds = entry.st_birthtimespec.tv_sec
        birthNanoseconds = entry.st_birthtimespec.tv_nsec
    }

    enum Location { case present(URL), deleted, unknown }

    func locate(near oldPath: URL) -> Location {
        guard let mount = MountedVolume(near: oldPath, expected: volumeUUID) else { return .unknown }
        var fsid = mount.fsid
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if fsgetpath(&buffer, buffer.count, &fsid, inode) > 0 {
            let candidate = URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
            return LinkedRootIdentity(at: candidate) == self ? .present(candidate) : .unknown
        }
        return errno == ENOENT && mount.stillAccessible() ? .deleted : .unknown
    }

    /// Previous releases stored identities for the episodes and a bookmark for the
    /// folder. Its embedded volume UUID survives even when the folder is gone.
    struct LegacyEpisodes: Sendable {
        let volume: String
        let inodes: [UInt64]

        init?(bookmark: Data?, fileIDs: [String?]) {
            guard !fileIDs.isEmpty, let bookmark,
                  let uuid = URL.resourceValues(forKeys: [.volumeUUIDStringKey], fromBookmarkData: bookmark)?.volumeUUIDString?.lowercased(),
                  UUID(uuidString: uuid) != nil else { return nil }
            var inodes = Set<UInt64>()
            for fileID in fileIDs {
                guard let fields = fileID?.split(separator: ":"), fields.count == 4, fields[0] == uuid,
                      let inode = UInt64(fields[1]), inode > 0, Int(fields[2]) != nil, Int(fields[3]) != nil else { return nil }
                inodes.insert(inode)
            }
            volume = uuid
            self.inodes = Array(inodes)
        }

        func allRemoved(near root: URL, cancelled: () -> Bool) -> Bool {
            var entry = stat()
            guard lstat(root.path, &entry) != 0, errno == ENOENT || errno == ENOTDIR,
                  let mount = MountedVolume(near: root, expected: volume) else { return false }
            var fsid = mount.fsid
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            for (index, inode) in inodes.enumerated() {
                if index.isMultiple(of: 128), cancelled() { return false }
                guard fsgetpath(&buffer, buffer.count, &fsid, inode) < 0 && errno == ENOENT else { return false }
            }
            return mount.stillAccessible()
        }
    }

    private struct MountedVolume {
        let parent: URL
        let uuid: String
        let fsid: fsid_t

        init?(near oldPath: URL, expected: String) {
            var parent = oldPath.deletingLastPathComponent()
            while access(parent.path, R_OK | X_OK) != 0 {
                guard errno == ENOENT || errno == ENOTDIR else { return nil }
                let next = parent.deletingLastPathComponent()
                guard next.path != parent.path else { return nil }
                parent = next
            }
            guard let mounted = localVolume(at: parent), mounted.uuid == expected else { return nil }
            self.parent = parent
            uuid = mounted.uuid
            fsid = mounted.fsid
        }

        func stillAccessible() -> Bool {
            // Check the same mount still exists and the caller can resolve IDs on it.
            var parentStat = stat()
            var control = fsid
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            return stat(parent.path, &parentStat) == 0 && localVolume(at: parent).map {
                $0.uuid == uuid && $0.fsid.val.0 == fsid.val.0 && $0.fsid.val.1 == fsid.val.1
            } == true && fsgetpath(&path, path.count, &control, UInt64(parentStat.st_ino)) > 0
        }
    }

    private static func localVolume(at url: URL) -> (uuid: String, fsid: fsid_t)? {
        var fs = statfs()
        guard statfs(url.path, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        let type = withUnsafeBytes(of: &fs.f_fstypename) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        guard type == "apfs" || type == "hfs",
              let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeSupportsPersistentIDsKey]),
              values.volumeSupportsPersistentIDs == true, let uuid = values.volumeUUIDString,
              UUID(uuidString: uuid) != nil else { return nil }
        return (uuid.lowercased(), fs.f_fsid)
    }
}
