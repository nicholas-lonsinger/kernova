#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaFileTree
import KernovaWire

/// The files a drag's list names, as this side finds them when the host takes the drag: one per file of the list, in
/// its order, a link left out. No file's bytes are read, and no folder is walked before ``sizes()``.
struct X11DraggedFiles: Sendable {
    /// One file of the drag.
    struct File: Sendable {
        let name: String
        /// Where a pull reads it, every symlink resolved; nil when none can, and nothing serves it.
        let path: String?
        let isFolder: Bool
        /// A regular file's bytes; 0 for a folder, and for what no pull can read.
        let size: UInt64
        /// Its type by its extension, an image's or none.
        let type: TypeDescriptor

        /// It as the drag's listing carries it.
        var offered: OfferedItem {
            var representation = Representation()
            representation.type = type
            representation.storage = isFolder ? .folder : .file
            representation.name = Data(PathComponent.itemName(name, untitledExtension: nil).utf8)
            representation.sizeEstimate = size
            var item = OfferedItem()
            item.representations = [representation]
            return item
        }
    }

    let files: [File]

    /// The files `entries` name, synchronously: a `stat(2)` and an open of each.
    init(_ entries: [X11FileList.Entry]) {
        let fileSystem = POSIXTreeFileSystem()
        files = entries.compactMap { entry in
            guard entry.isFile else { return nil }
            if case .path(let path) = entry, let found = X11CopiedFiles.readable(at: path, fileSystem) {
                let isFolder = found.status.kind == .directory
                return File(
                    name: found.name, path: found.path, isFolder: isFolder,
                    size: isFolder ? 0 : UInt64(max(found.status.size, 0)), type: found.type)
            }
            return File(
                name: X11CopiedFiles.lostName(of: entry), path: nil, isFolder: false, size: 0, type: TypeDescriptor())
        }
    }

    /// The bytes of each file, in order, synchronously: a regular file's size, and a walk of each folder.
    func sizes() -> [UInt64] {
        let fileSystem = POSIXTreeFileSystem()
        return files.map { file in
            guard file.isFolder, let path = file.path else { return file.size }
            return UInt64(
                max(LocalItem.estimatedByteCount(ofFolderAt: Array(path.utf8), fileSystem: fileSystem), 0))
        }
    }
}
#endif
