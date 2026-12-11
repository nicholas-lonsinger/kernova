#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaContainer
import KernovaFileTree
import KernovaWire

/// Why an item could not be read into a container, and the entry it failed at.
public struct TreeReadFailure: Error, Equatable, Sendable {
    /// What went wrong.
    public enum Reason: Equatable, Sendable {
        /// A file-system call failed.
        case system(TreeFileSystemError)
        /// The entry changed while it was read: replaced after its directory listed it, or a file whose size,
        /// modification time, compression or resource fork moved, or that ended before its size.
        case changed
        /// A directory the reader was inside was moved.
        case moved
        /// The entry's data is not on the volume — it is dataless, evicted by a File Provider such as iCloud
        /// Drive — and the access that downloads it left it so.
        case notLocal
        /// The container format cannot carry the entry.
        case notCarried(NotCarried)
        /// The files total more than the pull's byte ceiling.
        case exceedsByteCeiling(UInt64)
    }

    /// What about an entry the container format cannot carry.
    public enum NotCarried: Equatable, Sendable {
        /// The item is not what its representation's storage names: a directory for FOLDER, a regular file
        /// for FILE, either for FILE_OR_FOLDER.
        case rootType(FileKind)
        /// The entry is a FIFO, device, socket, or another type that is not a file, directory or symlink.
        case type(FileKind)
        /// The entry's header breaks a rule of `ValidatedEntry`: a name or symlink target past its limits, or
        /// an extended attribute name the format refuses.
        case entry(ContainerError)
        /// The entry's extended attributes do not fit one header record.
        case metadataTooLarge
    }

    /// The entry's path as byte components, first the item's own name.
    public let path: [[UInt8]]
    /// What went wrong.
    public let reason: Reason

    /// A failure of `reason` at `path`.
    ///
    /// - Parameters:
    ///   - path: The entry's path as byte components, first the item's own name.
    ///   - reason: What went wrong.
    public init(path: [[UInt8]], reason: Reason) {
        self.path = path
        self.reason = reason
    }

    /// The error a pull ends with for this failure.
    public var wireError: Kernova_V2_Error {
        var error = Kernova_V2_Error()
        var item = Kernova_V2_ItemFailure()
        item.path = path.map { Data($0) }
        switch reason {
        case .exceedsByteCeiling(let ceiling):
            error.code = .tooLarge
            error.limit = ceiling
        case .notCarried(.metadataTooLarge):
            error.code = .tooLarge
            error.limit = UInt64(ContainerRecord.maxHeaderPayload)
        case .system(let failure):
            error.code = .readFailed
            item.posixErrno = failure.code
        case .changed, .moved, .notLocal, .notCarried:
            error.code = .readFailed
        }
        error.posixErrno = item.posixErrno
        error.item = item
        error.debugDetail = reason.description
        return error
    }
}

extension TreeReadFailure.Reason: CustomStringConvertible {
    /// The reason in words, for a log; it names no entry.
    public var description: String {
        switch self {
        case .system(let failure): "a file-system call failed, errno \(failure.code)"
        case .changed: "it changed while it was read"
        case .moved: "a folder the read was inside was moved"
        case .notLocal: "its data is not on this volume, and reading it did not download it"
        case .notCarried(let what): "the container format cannot carry it: \(what)"
        case .exceedsByteCeiling(let ceiling): "the files total more than the pull's \(ceiling)-byte ceiling"
        }
    }
}
