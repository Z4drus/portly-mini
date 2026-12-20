import Darwin
import Foundation
import PortlyCore

/// Removes the folders named in `expiryCleanup` (`.next` by default) from a
/// server's working directory, after the run limit stopped it and its whole
/// process group has exited.
///
/// Deliberately narrow: only a plain name, only a real directory directly
/// inside the working directory (a symbolic link of that name is left alone,
/// and so is whatever it points to), and nothing at all while another running
/// server or temporary job works in the same directory.
enum BuildCacheCleanup {
    struct Removal: Equatable {
        let name: String
        /// Allocated size before removal, when it could be measured.
        let bytes: UInt64?
    }

    /// A name left in place, with the reason, for the server's log.
    struct Kept: Equatable {
        let name: String
        let reason: String
    }

    struct Outcome: Equatable {
        var removed: [Removal] = []
        var kept: [Kept] = []
    }

    /// The path two working directories are compared by.
    static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
    }

    /// Removes each of `names` from `directory` when it is safe to. `busy`
    /// says another running server or job uses the directory. Blocking: call
    /// it off the main queue.
    static func clean(directory: String, names: [String], busy: String?) -> Outcome {
        var outcome = Outcome()
        if let busy {
            outcome.kept = names.map { Kept(name: $0, reason: busy) }
            return outcome
        }
        let base = URL(fileURLWithPath: directory, isDirectory: true)
        for name in names {
            guard RunLimit.isValidCleanupName(name) else {
                outcome.kept.append(Kept(name: name, reason: "not a plain folder name"))
                continue
            }
            let target = base.appendingPathComponent(name)
            var info = stat()
            guard lstat(target.path, &info) == 0 else { continue } // Nothing there.
            switch info.st_mode & S_IFMT {
            case S_IFLNK:
                outcome.kept.append(Kept(name: name, reason: "it is a symbolic link"))
                continue
            case S_IFDIR:
                break
            default:
                outcome.kept.append(Kept(name: name, reason: "it is not a folder"))
                continue
            }
            let bytes = allocatedSize(of: target)
            do {
                try FileManager.default.removeItem(at: target)
                outcome.removed.append(Removal(name: name, bytes: bytes))
            } catch {
                outcome.kept.append(Kept(name: name, reason: "it could not be removed: \(error.localizedDescription)"))
            }
        }
        return outcome
    }

    /// Sum of the allocated sizes below `folder`. Symbolic links are counted
    /// as links, never followed.
    static func allocatedSize(of folder: URL) -> UInt64? {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isSymbolicLinkKey]
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else {
            return nil
        }
        var total: UInt64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            total += UInt64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }

    /// `.next (312 MB)`, for the log line.
    static func describe(_ removal: Removal) -> String {
        guard let bytes = removal.bytes else { return removal.name }
        return "\(removal.name) (\(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)))"
    }
}
