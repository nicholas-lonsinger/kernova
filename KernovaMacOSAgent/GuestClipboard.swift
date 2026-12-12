import AppKit
import Foundation
import KernovaClipboardItems
import KernovaLogging
import KernovaPasteboard
import KernovaStaging

/// The macOS guest's clipboard: the agents' ``SessionPeerClipboard`` over the guest's pasteboard, and what its end
/// does shown as ``activity``. The Mac shows its transfers and the refusals it raises.
@MainActor
final class GuestClipboard {
    /// The logger a clipboard logs through unless it is built with another.
    nonisolated static let defaultLogger = KernovaLogger(
        subsystem: "app.kernova.macosagent", category: "GuestClipboard")

    /// The guest's clipboard over the session peer's CLIPBOARD items.
    let peer: SessionPeerClipboard

    /// The latest clipboard activity, for the menu-bar status line.
    private(set) var activity: ClipboardActivity = .disabled

    /// A clipboard over `pasteboard`, landing the host's representations and calling in copied promises under
    /// `stagingRoot`, logging through `logger`.
    init(
        pasteboard: any ClipboardPasteboard, stagingRoot: ProcessStagingRoot,
        logger: KernovaLogger = GuestClipboard.defaultLogger
    ) {
        // Its own provider registry: the providers it holds are the guest pasteboard's alone.
        let clipboard = NSPasteboardClipboard(
            pasteboard: pasteboard, stagingLabel: SessionPeerClipboard.stagingLabel, stagingRoot: stagingRoot,
            providerRegistry: LazyClipboardProviderRegistry())
        peer = SessionPeerClipboard(clipboard: clipboard, stagingRoot: stagingRoot, logger: logger)
        peer.onEvent = { [weak self] in self?.heard($0) }
    }

    /// The general pasteboard's clipboard.
    convenience init(stagingRoot: ProcessStagingRoot) {
        self.init(pasteboard: NSPasteboard.general, stagingRoot: stagingRoot)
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
        case .published(.written), .published(.writtenWithoutFiles),
            .published(.filesNotPublished(_, _, written: true)):
            activity = .offeredFromHost
        case .served:
            activity = .sentToHost
        case .landed:
            activity = .receivedFromHost
        case .readBegan, .readEnded, .notAdmitted, .published, .retracted, .requestRefused, .askRefused,
            .refusalTold:
            break
        }
    }
}
