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
