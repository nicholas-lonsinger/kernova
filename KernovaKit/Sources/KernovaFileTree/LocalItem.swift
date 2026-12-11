#if canImport(Darwin) || os(Linux)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// A file or folder on this machine that a copy or a drop names, as a pull of it reads it.
public enum LocalItem {
    /// How many entries a folder's estimate visits before it stops, so a tree of any size is walked in bounded time.
    private static let estimateEntryCap = 500_000

    /// Opens `path` for reading, as a pull opens it, and closes it: `0`, or the `errno` the open failed with.
    /// Neither `stat(2)` nor `access(2)` answers whether that open succeeds: a file in a guest's Photos library,
    /// mode `0644`, passed `isReadableFile(atPath:)` at a copy and failed the agent's open `EPERM` at its paste
    /// (macOS 27.2 guest, 2026-11-04), the privacy system refusing a process with no grant.
    public static func openForReading(_ path: String) -> Int32 {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return errno }
        close(descriptor)
        return 0
    }

    /// The bytes a pull of the folder at the absolute path `path` reads, estimated: the sizes of the regular files
    /// beneath it, reached as `TreeReader` reaches them, following no symlink; `0` when it is not a folder that can
    /// be opened. An entry that cannot be read counts nothing.
    public static func estimatedByteCount<FileSystem: TreeFileSystem>(
        ofFolderAt path: [UInt8], fileSystem: FileSystem
    ) -> Int {
        guard let root = try? fileSystem.status(of: path, in: treeRootDirectory), root.kind == .directory,
            let opened = listedDirectory(path, in: treeRootDirectory, fileSystem)
        else { return 0 }
        var cursor = DirectoryCursor(
            fileSystem: fileSystem, descriptor: opened.descriptor, status: opened.status, names: opened.names,
            frame: ())
        var total = 0
        var visited = 0
        while true {
            guard let name = cursor.nextName() else {
                if cursor.isAtTop { return total }
                guard (try? cursor.ascend()) != nil else { return total }
                continue
            }
            visited += 1
            guard visited <= estimateEntryCap else { return total }
            guard let status = try? fileSystem.status(of: name, in: cursor.descriptor) else { continue }
            switch status.kind {
            case .regular:
                total &+= Int(clamping: status.size)
            case .directory:
                guard let child = listedDirectory(name, in: cursor.descriptor, fileSystem) else { continue }
                cursor.descend(into: child.descriptor, status: child.status, names: child.names, frame: ())
            default:
                continue
            }
        }
    }

    /// ``estimatedByteCount(ofFolderAt:fileSystem:)`` of the folder at `path` on this machine's volumes.
    public static func estimatedByteCount(ofFolderAt path: String) -> Int {
        estimatedByteCount(ofFolderAt: Array(path.utf8), fileSystem: POSIXTreeFileSystem())
    }

    /// The directory `name` in `directory`, open, with its status and its names; nil when any of them cannot be read.
    private static func listedDirectory<FileSystem: TreeFileSystem>(
        _ name: [UInt8], in directory: Int32, _ fileSystem: FileSystem
    ) -> (descriptor: Int32, status: FileStatus, names: [[UInt8]])? {
        guard let descriptor = try? fileSystem.openDirectory(name, in: directory) else { return nil }
        guard let status = try? fileSystem.status(of: descriptor), let names = try? fileSystem.names(in: descriptor)
        else {
            fileSystem.close(descriptor)
            return nil
        }
        return (descriptor, status, names)
    }
}
#endif
