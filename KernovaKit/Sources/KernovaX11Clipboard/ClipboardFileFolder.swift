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
/// before any of them has landed, and each lands as an application first opens its path.
public protocol ClipboardFileFolder: Sendable {
    /// Serves the FILE or FOLDER each of `publication`'s items is published as, and answers each one's absolute path,
    /// in item order.
    func publish(_ publication: ClipboardPublication) -> [[UInt8]]
    /// Stops serving offer `token`'s files: their paths are gone, and what of them is still landing fails.
    func withdraw(offer token: Data)
}
#endif
