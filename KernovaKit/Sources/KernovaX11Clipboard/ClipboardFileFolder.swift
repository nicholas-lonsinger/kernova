#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaClipboardItems
import KernovaWire

/// Where a clipboard's files from the far side come from: a folder serving them, or why there is none.
public enum ClipboardFiles: Sendable {
    case folder(any ClipboardFileFolder)
    case absent(ClipboardFilesAbsence)
}

/// The folder the far side's files are pasted from on this side: a publication's files are named by paths in it
/// before any of them has landed, a file pulled as an application first reads it, and a folder as one first lists it.
public protocol ClipboardFileFolder: Sendable {
    /// Serves the FILE or FOLDER each of `publication`'s items is published as, for as long as the registration
    /// returned stands; nil when it serves none. An offer's files are published once.
    func publish(_ publication: ClipboardPublication) -> (any ClipboardFolderRegistration)?
}

/// One publication's hold on the folder's paths for its files.
public protocol ClipboardFolderRegistration: Sendable {
    /// Each published file's absolute path, in item order, every one served before the registration is returned.
    var paths: [[UInt8]] { get }
    /// Drops this hold: the offer's paths are gone, what of them is still landing fails, and what landed goes once
    /// nothing reads it.
    func withdraw()
}
#endif
