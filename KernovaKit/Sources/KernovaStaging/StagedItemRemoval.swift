#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import KernovaFileTree

/// Removes staged content outright: a file, a symlink (never its target), or
/// a directory tree of any depth and any mode, through ``TreeRemoval``.
///
/// On Darwin, `FileManager.removeItem` and `removefile(3)` remove nothing from a tree
/// whose paths run past `PATH_MAX` or that holds a directory its owner cannot
/// write (docs/research/2026-10-23-applearchive-extract-semantics.md, finding
/// 12), and `REMOVEFILE_ALLOW_LONG_PATHS` changes the process's working
/// directory, which its man page says makes it not thread safe.
///
/// For app-internal files only: a file the user can see goes to the Trash.
public enum StagedItemRemoval {
    /// Removes the item at `url`.
    ///
    /// - Throws: the `POSIXError` of the first call that failed — `ENOENT`
    ///   when nothing is at `url` — or, when a directory was moved out from
    ///   under the removal, a failure naming no reason. What was removed
    ///   before it stays removed.
    public static func remove(at url: URL) throws {
        do {
            try TreeRemoval.remove(Array(url.path.utf8), in: treeRootDirectory, on: POSIXTreeFileSystem())
        } catch let error as TreeFileSystemError {
            throw POSIXError(errno: error.code)
        } catch DirectoryCursorFailure.system(let error) {
            throw POSIXError(errno: error.code)
        }
    }
}
#endif
