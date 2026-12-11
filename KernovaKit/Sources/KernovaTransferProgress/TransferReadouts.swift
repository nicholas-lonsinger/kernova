#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// Where an owner reports the readouts of the transfers it runs: on `reporter`, under the far side's name
/// `peerName`, each readout showing once it has run `revealDelay`, timed on `clock`.
public struct TransferReadouts: Sendable {
    public let reporter: ClipboardTransferReporter
    public let peerName: String
    public let revealDelay: TimeInterval
    public let clock: any EngineClock

    public init(
        reporter: ClipboardTransferReporter, peerName: String,
        revealDelay: TimeInterval = ClipboardTransferOperation.defaultRevealDelay,
        clock: any EngineClock = makePlatformEngineClock()
    ) {
        self.reporter = reporter
        self.peerName = peerName
        self.revealDelay = revealDelay
        self.clock = clock
    }
}

extension TransferReadouts {
    /// Begins transfer `unit` of a run of pulls something else asks for — a paste's app, a drag's destination, an ask
    /// on the peer this side serves — moving `direction`, on `run`, the owner's readout of the run under way, and
    /// returns the readout it began on.
    ///
    /// The owner reports one readout per run: a run ends at its idle gap with nothing in flight
    /// (``ClipboardTransferOperation/finishWhenIdle()``) or as its owner ends it, and the next pull starts the next
    /// one, which becomes `run`. A new run is floored at `unlanded()`, the size estimate of each item the owner has
    /// yet to land, so its bar measures them all from its first pull and counts nothing an earlier run landed; an
    /// estimate of 0, which may mean unknown, leaves it counting files until each of them knows its size, as its
    /// landing declares it (``ClipboardTransferOperation/unitProgressed(id:landed:declared:declaredWhole:name:)``).
    ///
    /// A run of a `concealed` offer counts its items alone: it holds no byte figure and no name, so neither its
    /// readout nor a line it logs says how long a password is.
    ///
    /// Called under whatever orders the starts of the owner's pulls, which is where `onCancelRequested` commits a
    /// Cancel (``ClipboardTransferOperation/endCancelledIfLive()``).
    @discardableResult
    public func beginPull(
        unit: UInt64, expectedBytes: UInt64, name: String?, concealed: Bool, on run: inout ClipboardTransferOperation?,
        as gesture: ClipboardTransferGesture, direction: ClipboardProgressSnapshot.Direction,
        unlanded: () -> [UInt64], onCancelRequested: @escaping @MainActor @Sendable (ClipboardTransferOperation) -> Bool
    ) -> ClipboardTransferOperation {
        let estimate = concealed ? 0 : expectedBytes
        let name = concealed ? nil : name
        if let run, run.unitBegan(id: unit, expectedBytes: estimate, name: name) { return run }
        let estimates = unlanded()
        let started = ClipboardTransferOperation(
            gesture: gesture, direction: direction, peerName: peerName,
            expectedBytes: ClipboardTransferOperation.expectedBytes(estimates: estimates),
            expectedItems: estimates.count, concealed: concealed, revealDelay: revealDelay, clock: clock,
            onCancelRequested: onCancelRequested, reporter: reporter)
        started.unitBegan(id: unit, expectedBytes: estimate, name: name)
        run = started
        return started
    }
}
