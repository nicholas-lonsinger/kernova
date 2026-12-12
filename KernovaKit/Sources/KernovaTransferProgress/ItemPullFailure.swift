#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

import KernovaAgentCore
import KernovaWire

/// Why one item's pull failed, when the failure is the item's own and the transfer's other items go on. The side
/// serving a pull reads the item; the side landing it writes it.
public enum ItemPullFailure: Equatable, Sendable {
    /// The landing side was not permitted (`EPERM`, `EACCES`) to write the item where it lands.
    case refused
    /// The serving side could not read the item, at `entry` when it named the entry.
    case unreadable(entry: ItemEntry?)
    /// The item's bytes arrived but the landing side could not write them, at `entry` when it named the entry: an
    /// entry its volume would not store, or a write that failed.
    case unwritable(entry: ItemEntry?)
    /// The serving side had nothing to serve for the item.
    case unsupplied
    /// The item changed on the serving side after it was offered, or after an earlier pull of it began, so the landing
    /// side refused it: `entry` when the refusal named it. A new copy offers it as it is.
    case changed(entry: ItemEntry?)
    /// Any other failure of the item's own.
    case failed
}

extension ClipboardTransferFailure {
    /// What a transfer whose pull ended in `error` failed with: the one reading of a pull's ending error, which
    /// every owner of a pull shares, on either side of it, and each decides from whether the failure ends its
    /// other pulls.
    ///
    /// `fileCount` is how many files a drop or a drag was still carrying, for a pull its offer's or connection's
    /// end interrupted; nil for a paste, which speaks of the clipboard. `limitBytes` is the ceiling a `TOO_LARGE`
    /// pull was over as its owner set it, the error's own limit when nil: a pull ordered against what is left of a
    /// budget carries the remainder as its limit.
    public init(pullEndedWith error: WireError, fileCount: Int?, limitBytes: UInt64? = nil) {
        switch error.code {
        case .itemOfferStale, .cancelled, .shuttingDown: self = .interrupted(fileCount: fileCount)
        case .tooLarge: self = .tooLarge(limitBytes: Int(clamping: limitBytes ?? error.limit))
        case .readFailed: self = .itemFailed(.unreadable(entry: ItemEntry(namedBy: error)))
        case .itemRepresentationUnavailable: self = .itemFailed(.unsupplied)
        case .itemChanged: self = .itemFailed(.changed(entry: ItemEntry(namedBy: error)))
        case .writeFailed: self = Self.writeFailed(error)
        case .itemUnpackRefused, .itemDecmpfsRefused: self = .itemFailed(.unwritable(entry: ItemEntry(namedBy: error)))
        default: self = .transferFailed
        }
    }

    /// What a pull whose landing could not be written, as `error` says, failed with: a full volume or a refused
    /// write names no entry, since neither is the entry's own.
    private static func writeFailed(_ error: WireError) -> Self {
        // Only a POSIX side lands a pull, so only its errno names a full volume or a refused write.
        #if canImport(Darwin) || os(Linux)
        switch error.posixErrno {
        case ENOSPC, EDQUOT: return .diskFull(needed: nil, available: nil)
        case EPERM, EACCES: return .itemFailed(.refused)
        default: break
        }
        #endif
        return .itemFailed(.unwritable(entry: ItemEntry(namedBy: error)))
    }
}

extension ItemEntry {
    /// The entry `error` names, its item's own name first, bytes that aren't UTF-8 replaced; nil when it names
    /// none.
    init?(namedBy error: WireError) {
        self.init((error.item?.path ?? []).map { String(decoding: $0, as: UTF8.self) })
    }
}
