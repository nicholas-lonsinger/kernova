import AppKit
import Foundation
import KernovaClipboardItems
import KernovaLogging
import KernovaPasteboard
import KernovaStaging

/// The macOS guest's clipboard: the agents' ``SessionPeerClipboard`` over the guest's pasteboard, and what its end
/// does shown as ``activity`` and its retractions logged. The end reports its refusals and its pastes' readouts on the
/// agent's transfer reporter.
@MainActor
final class GuestClipboard {
    /// The logger a clipboard logs through unless it is built with another.
    nonisolated static let defaultLogger = KernovaLogger(
        subsystem: "app.kernova.macosagent", category: "GuestClipboard")

    private let logger: KernovaLogger

    /// The guest's clipboard over the session peer's CLIPBOARD items.
    let peer: SessionPeerClipboard

    /// The latest clipboard activity, for the menu-bar status line.
    private(set) var activity: ClipboardActivity = .disabled

    /// A clipboard over `pasteboard`, landing the host's representations and calling in copied promises under
    /// `stagingRoot`, reporting as `reports` says and logging through `logger`.
    init(
        pasteboard: any ClipboardPasteboard, stagingRoot: ProcessStagingRoot, reports: ClipboardEndReports,
        logger: KernovaLogger = GuestClipboard.defaultLogger
    ) {
        self.logger = logger
        // Its own provider registry: the providers it holds are the guest pasteboard's alone.
        let clipboard = NSPasteboardClipboard(
            pasteboard: pasteboard, stagingLabel: SessionPeerClipboard.stagingLabel, stagingRoot: stagingRoot,
            providerRegistry: LazyClipboardProviderRegistry())
        peer = SessionPeerClipboard(clipboard: clipboard, stagingRoot: stagingRoot, reports: reports, logger: logger)
        peer.end.onEvent = { [weak self] in self?.heard($0) }
    }

    /// The general pasteboard's clipboard.
    convenience init(stagingRoot: ProcessStagingRoot, reports: ClipboardEndReports) {
        self.init(pasteboard: NSPasteboard.general, stagingRoot: stagingRoot, reports: reports)
    }

    // MARK: What the end did

    private func heard(_ event: ClipboardEndEvent) {
        switch event {
        case .linkChanged(connected: false):
            activity = .disabled
        case .linkChanged(connected: true):
            if case .disabled = activity { activity = .enabled }
        case .readEnded(_, .offered):
            activity = .offeredToHost
        case .published(.written), .published(.writtenWithoutFiles):
            activity = .offeredFromHost
        case .served:
            activity = .sentToHost
        case .landed:
            activity = .receivedFromHost
        case .retracted(let retraction, let ending):
            guard let line = ClipboardRetractionLog.line(retraction, on: .guest, because: ending) else { return }
            logger.log(.notice, "\(line, privacy: .public)")
        case .readBegan, .readEnded, .notAdmitted, .published, .requestRefused, .pasteRefused:
            break
        }
    }
}
