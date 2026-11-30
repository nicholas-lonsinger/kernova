import Foundation
import KernovaAgentCore
import KernovaKit
import KernovaTransferProgress

/// Pure text mappers for the guest agent's menu-bar dropdown.
enum AgentMenuText {
    static func about() -> String { "About Kernova Guest Agent" }

    static func hostStatusLine(_ state: HostConnectionState) -> String {
        switch state {
        case .connecting: return "Connecting to host…"
        case .connected: return "Connected to host"
        case .unresponsive: return "Host not responding"
        }
    }

    static func statusSubmenu() -> String { "Status" }

    static func logForwardingLine(_ enabled: Bool) -> String {
        "Log Forwarding: \(enabled ? "enabled" : "disabled")"
    }

    static func clipboardLine(_ activity: ClipboardActivity) -> String {
        switch activity {
        case .enabled: return "Clipboard: enabled"
        case .offeredToHost: return "Clipboard: shared with host"
        case .offeredFromHost: return "Clipboard: shared from host"
        case .sentToHost: return "Clipboard: sent to host"
        case .receivedFromHost: return "Clipboard: received from host"
        case .disabled: return "Clipboard: disabled"
        }
    }

    /// The line for a transfer that did not deliver what its gesture asked for, as this guest saw it; nil for one
    /// that did.
    ///
    /// A paste or a drop that stops partway says it didn't finish, not that nothing arrived: what landed before
    /// stays.
    static func refusalLine(_ finish: ClipboardTransferFinish) -> String? {
        guard let failure = finish.failure else { return nil }
        switch finish.gesture {
        case .forward:
            return forwardLine(failure)
        case .copy, .paste:
            return "Clipboard: \(pasteDetail(failure))"
        case .drop, .dragOut:
            return "Drop: \(dropDetail(failure))"
        }
    }

    /// What became of a copy made here, offered to the host.
    private static func forwardLine(_ failure: ClipboardTransferFailure) -> String {
        guard case .itemsSkipped(let skipped) = failure else {
            return "Clipboard: nothing in that copy could be shared"
        }
        return "Clipboard: shared with host — \(skipped) item\(skipped == 1 ? "" : "s") not in full"
    }

    /// Why the host's clipboard was not written here whole, or a paste of it did not finish.
    private static func pasteDetail(_ failure: ClipboardTransferFailure) -> String {
        switch failure {
        case .tooLarge(let limitBytes):
            return "too large to paste — over the \(ClipboardPasteLimit.displayLimit(limitBytes)) transfer limit"
        case .filesLeftOut(_, let limitBytes):
            return "files left out — over the \(ClipboardPasteLimit.displayLimit(limitBytes)) transfer limit"
        case .diskFull:
            return "not enough disk space to paste"
        case .interrupted:
            return "sharing with the host stopped mid-transfer, so the paste didn't finish"
        case .timedOut:
            return "the transfer from the host timed out, so the paste didn't finish"
        case .itemFailed(.unreadable(let entry)):
            return "the host couldn't read \(entry.map(quoted) ?? "what was copied"), so the paste didn't finish"
        case .itemFailed(.unsupplied):
            return "the host could no longer supply what was copied, so the paste didn't finish"
        case .itemFailed(.unwritable(let entry?)):
            return "\(quoted(entry)) couldn't be saved here, so the paste didn't finish"
        case .itemFailed(.refused), .itemFailed(.unwritable(nil)):
            return "what was copied couldn't be saved here, so the paste didn't finish"
        case .itemFailed(.failed), .transferFailed, .shortfall, .itemsSkipped, .itemsUnreadable, .sendFailed,
            .dropStopped, .nothingToCopy:
            return "paste failed"
        }
    }

    /// Why a drop from the host did not finish.
    private static func dropDetail(_ failure: ClipboardTransferFailure) -> String {
        switch failure {
        case .diskFull:
            return "not enough disk space, so the drop didn't finish"
        case .itemFailed(.refused):
            return "the guest agent isn't allowed to save in Downloads, so the drop didn't finish"
        case .itemFailed(.unwritable(let entry)):
            return "\(entry.map(quoted) ?? "a dropped item") couldn't be saved in Downloads, so the drop didn't finish"
        case .interrupted:
            return "the files stopped arriving from the host, so the drop didn't finish"
        case .tooLarge, .timedOut, .transferFailed, .itemFailed, .shortfall, .itemsSkipped, .itemsUnreadable,
            .sendFailed, .dropStopped, .nothingToCopy, .filesLeftOut:
            return "the drop didn't finish"
        }
    }

    /// `entry`'s path from its item, quoted.
    private static func quoted(_ entry: ItemEntry) -> String {
        "\u{201C}\(entry.components.joined(separator: "/"))\u{201D}"
    }

    static func quit() -> String { "Quit Kernova Guest Agent" }
}
