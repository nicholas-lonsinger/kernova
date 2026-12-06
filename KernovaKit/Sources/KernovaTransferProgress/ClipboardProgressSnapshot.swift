#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// One clipboard operation's aggregate transfer progress — the single value every
/// Kernova progress surface renders.
///
/// **Aggregate per operation, never per file.** `bytesTransferred`/`totalBytes`
/// span every transfer the operation makes, sequential or concurrent, so a bar
/// built from this climbs once instead of refilling per file.
public struct ClipboardProgressSnapshot: Equatable, Sendable {
    /// Which way the bytes are moving, from the rendering side's point of view.
    public enum Direction: Equatable, Sendable {
        /// Arriving here.
        case inbound
        /// Leaving here — serving a peer's pull of content this side offered.
        case outbound
    }

    /// Which way the bytes are moving.
    public let direction: Direction
    /// Display name of the machine on the other end — the VM's name on the host,
    /// "Mac" in the guest.
    public let peerName: String
    /// What is currently streaming — a flat file by its own name, a folder's
    /// children by the *folder's* name (concurrent children would flicker through
    /// sibling filenames) — or `nil` when nothing is in flight.
    public let currentItemName: String?
    /// Files fully transferred so far.
    public let filesCompleted: Int
    /// Files the operation expects to transfer.
    public let fileCount: Int
    /// Bytes moved across the whole operation; 0 unless ``bytesKnown``.
    public let bytesTransferred: UInt64
    /// Bytes the whole operation expects to move; 0 unless ``bytesKnown``.
    public let totalBytes: UInt64
    /// Whether the operation knows how many bytes it moves. One that does not
    /// measures its progress in files alone, and says nothing of bytes.
    public let bytesKnown: Bool
    /// Recent throughput, or `nil` before enough samples to estimate one.
    public let bytesPerSecond: Double?
    /// Estimated seconds until the operation finishes, or `nil` when it can't be
    /// estimated (no rate yet, or nothing left to move).
    public let secondsRemaining: Double?
    /// The user action this operation serves, which decides its headline and
    /// whether its readout may show in the status item's callout by itself.
    public let gesture: ClipboardTransferGesture
    /// How long this operation has been running.
    public let elapsedSeconds: TimeInterval
    /// Whether the user can stop this operation — what puts a Cancel affordance
    /// on the readout. A surface must not offer one otherwise: the transfers
    /// behind an operation with nothing to cancel would keep running.
    public let isCancellable: Bool
    /// Which operation this readout measures, so a Cancel on it stops that one
    /// and not whichever transfer happens to be newest when the click lands.
    public let operationID: ClipboardTransferOperationID
    /// How many further operations for this peer are running behind this
    /// readout, where only one can be shown.
    ///
    /// Filled in by the reporter, which is the only thing that sees them all.
    public let pendingBehind: Int
    /// Whether any of the operation's transfers has begun. One with none begun is
    /// waiting on the far side to start.
    public let hasBegun: Bool

    /// Creates a snapshot of one clipboard operation in flight.
    public init(
        direction: Direction, peerName: String, currentItemName: String?, filesCompleted: Int,
        fileCount: Int, bytesTransferred: UInt64, totalBytes: UInt64, bytesPerSecond: Double?,
        secondsRemaining: Double?, gesture: ClipboardTransferGesture,
        elapsedSeconds: TimeInterval, isCancellable: Bool = false,
        operationID: ClipboardTransferOperationID = .unattached,
        pendingBehind: Int = 0, bytesKnown: Bool = true, hasBegun: Bool = true
    ) {
        self.direction = direction
        self.peerName = peerName
        self.currentItemName = currentItemName
        self.filesCompleted = filesCompleted
        self.fileCount = fileCount
        self.bytesTransferred = bytesKnown ? bytesTransferred : 0
        self.totalBytes = bytesKnown ? totalBytes : 0
        self.bytesKnown = bytesKnown
        self.bytesPerSecond = bytesPerSecond
        self.secondsRemaining = secondsRemaining
        self.gesture = gesture
        self.elapsedSeconds = elapsedSeconds
        self.isCancellable = isCancellable
        self.operationID = operationID
        self.pendingBehind = pendingBehind
        self.hasBegun = hasBegun
    }

    /// Progress as a `0...1` fraction, clamped: of the bytes, or of the files
    /// unless ``bytesKnown``; a zero total reads as 0.
    public var fractionComplete: Double {
        let (done, total) =
            bytesKnown
            ? (Double(bytesTransferred), Double(totalBytes)) : (Double(filesCompleted), Double(fileCount))
        guard total > 0 else { return 0 }
        return min(1, max(0, done / total))
    }

    /// The same readout as it stands `seconds` later with nothing reported in
    /// between: run that much longer, with that much less of its estimate left.
    package func aged(by seconds: TimeInterval) -> ClipboardProgressSnapshot {
        guard seconds > 0 else { return self }
        return ClipboardProgressSnapshot(
            direction: direction, peerName: peerName, currentItemName: currentItemName,
            filesCompleted: filesCompleted, fileCount: fileCount,
            bytesTransferred: bytesTransferred, totalBytes: totalBytes,
            bytesPerSecond: bytesPerSecond,
            secondsRemaining: secondsRemaining.map { max(0, $0 - seconds) }, gesture: gesture,
            elapsedSeconds: elapsedSeconds + seconds, isCancellable: isCancellable,
            operationID: operationID, pendingBehind: pendingBehind, bytesKnown: bytesKnown, hasBegun: hasBegun)
    }

    /// The same readout with ``pendingBehind`` set, for the reporter to stamp
    /// what the operation itself cannot see.
    public func withPendingBehind(_ count: Int) -> ClipboardProgressSnapshot {
        guard count != pendingBehind else { return self }
        return ClipboardProgressSnapshot(
            direction: direction, peerName: peerName, currentItemName: currentItemName,
            filesCompleted: filesCompleted, fileCount: fileCount,
            bytesTransferred: bytesTransferred, totalBytes: totalBytes,
            bytesPerSecond: bytesPerSecond, secondsRemaining: secondsRemaining, gesture: gesture,
            elapsedSeconds: elapsedSeconds, isCancellable: isCancellable, operationID: operationID,
            pendingBehind: count, bytesKnown: bytesKnown, hasBegun: hasBegun)
    }
}
