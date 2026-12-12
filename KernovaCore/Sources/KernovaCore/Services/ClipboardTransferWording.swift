import Foundation
import KernovaClipboardItems
import KernovaTransferProgress

/// The sentences one refused clipboard or drop transfer is rendered with,
/// derived once from the failure and the gesture that produced it.
///
/// Every surface reads the same value: the status-item notice takes `headline`
/// and `message`, and the dropdown's per-VM line takes `menuLine`.
package struct ClipboardTransferWording: Equatable {
    /// The notice's bold first line, naming the VM and which direction the
    /// clipboard failed to move in.
    package let headline: String
    /// The full sentence — the notice's body.
    package let message: String
    /// The compact fragment under the VM's dropdown row, with no trailing period
    /// since it reads as a menu line rather than prose.
    package let menuLine: String

    /// What a copy written without its `count` files over `limitBytes` says.
    private static func filesLeftOutMessage(count: Int, limitBytes: Int) -> String {
        let files = count == 1 ? "Its file was" : "Its \(count) files were"
        return "\(files) left out — over the \(ClipboardPasteLimit.displayLimit(limitBytes)) clipboard transfer limit."
    }

    /// What a copy to the Mac refused whole over `limitBytes` says.
    package static func overCopyBudgetMessage(limitBytes: Int) -> String {
        "Too large to copy to your Mac — over the \(ClipboardPasteLimit.displayLimit(limitBytes)) clipboard transfer limit."
    }

    /// The wording for a refused transfer.
    ///
    /// A failure the peer reported is composed from its machine-readable code,
    /// never from its message text: the sentence a user reads is written on this
    /// side.
    ///
    /// Every paste-fire refusal says the paste did not finish, not that nothing
    /// was pasted: the pasteboard fires once per item, so an earlier item's file
    /// may already have landed. "Sharing stopped" covers every way the session
    /// ends — the VM stopping, the toggle, a reconnect — where "the VM
    /// disconnected" would name only one.
    package static func wording(for refusal: ClipboardTransferRefusal, vmName: String) -> ClipboardTransferWording {
        let failure = refusal.failure
        let vm = quoted(vmName)

        switch (failure, refusal.gesture) {
        case (_, .dragOut):
            return dragOutWording(for: failure, vm: vm)

        case (_, .drop):
            return dropWording(for: failure, vm: vm)

        case (_, .peerAsk):
            return peerAskWording(for: failure, vm: vm)

        case (.diskFull(let needed, let available), let gesture):
            let detail = diskFullDetail(needed: needed, available: available)
            let base = "Not enough disk space to receive the clipboard payload"
            return ClipboardTransferWording(
                headline: headline(for: gesture, vm: vm),
                message: detail.isEmpty ? base : "\(base) (\(detail))",
                menuLine: "Clipboard: paste from the guest failed")

        case (.tooLarge(let limitBytes), .copy):
            return ClipboardTransferWording(
                headline: "Clipboard not copied from \(vm).",
                message: overCopyBudgetMessage(limitBytes: limitBytes),
                menuLine: "Clipboard: too large to copy to your Mac")

        case (.tooLarge(let limitBytes), .forward):
            return ClipboardTransferWording(
                headline: "Clipboard not copied to \(vm).",
                message:
                    "Too large to copy to the VM — over the \(ClipboardPasteLimit.displayLimit(limitBytes)) clipboard transfer limit.",
                menuLine: "Clipboard: too large to copy to the guest")

        case (.nothingToCopy, .copy):
            return ClipboardTransferWording(
                headline: "Clipboard not copied from \(vm).",
                message: "The guest\u{2019}s clipboard holds nothing that can be copied.",
                menuLine: "Clipboard: nothing to copy from the guest")

        case (.nothingToCopy, _):
            return ClipboardTransferWording(
                headline: "Clipboard not copied to \(vm).",
                message: "The Mac clipboard holds nothing that can be copied.",
                menuLine: "Clipboard: nothing to copy to the guest")

        case (.tooLarge(let limitBytes), _):
            return ClipboardTransferWording(
                headline: "Clipboard not pasted from \(vm).",
                message:
                    "Too large to paste on your Mac — over the \(ClipboardPasteLimit.displayLimit(limitBytes)) clipboard transfer limit.",
                menuLine: "Clipboard: too large to paste on your Mac")

        case (.filesLeftOut(let count, let limitBytes), .copy):
            return ClipboardTransferWording(
                headline: "Clipboard copied from \(vm) without its files.",
                message: filesLeftOutMessage(count: count, limitBytes: limitBytes),
                menuLine: "Clipboard: files left out, too large to copy to your Mac")

        case (.filesLeftOut(let count, let limitBytes), _):
            return ClipboardTransferWording(
                headline: "Clipboard copied to \(vm) without its files.",
                message: filesLeftOutMessage(count: count, limitBytes: limitBytes),
                menuLine: "Clipboard: files left out, too large to copy to the guest")

        case (.filesNotPublished(_, let absence), _):
            return ClipboardTransferWording(
                headline: "Files not copied to \(vm).",
                message: absence.reason,
                menuLine: "Clipboard: files can't be pasted in the guest")

        case (.interrupted, _):
            return ClipboardTransferWording(
                headline: "Clipboard not pasted from \(vm).",
                message:
                    "Clipboard sharing with the VM stopped mid-transfer, so the paste didn\u{2019}t finish.",
                menuLine: "Clipboard: paste from the guest failed")

        case (.sourceChanged, _):
            return ClipboardTransferWording(
                headline: "Clipboard not pasted from \(vm).",
                message: "The VM\u{2019}s copy was replaced mid-transfer, so the paste didn\u{2019}t finish.",
                menuLine: "Clipboard: the guest's copy was replaced mid-paste")

        case (.timedOut, _):
            return ClipboardTransferWording(
                headline: "Clipboard not pasted from \(vm).",
                message: "The transfer from the guest timed out, so the paste didn\u{2019}t finish.",
                menuLine: "Clipboard: paste from the guest timed out")

        case (.transferFailed, .copy):
            return ClipboardTransferWording(
                headline: "Clipboard not copied from \(vm).",
                message: "The guest\u{2019}s clipboard couldn\u{2019}t be copied to the Mac.",
                menuLine: "Clipboard: copy from the guest failed")

        case (.transferFailed, .forward):
            return ClipboardTransferWording(
                headline: "Clipboard not copied to \(vm).",
                message: "The Mac clipboard couldn\u{2019}t be copied to the VM.",
                menuLine: "Clipboard: copy to the guest failed")

        // What asks a clipboard for the far side's copy is any consumer, not only a paste: GNOME's clipboard manager
        // asks for a new owner's text or image at once (docs/research/2026-12-06-linux-background-clipboard.md).
        case (.askRefused, .forward):
            return askRefusedWording(
                headline: "Clipboard not fully copied to \(vm).", asker: "Something in the VM",
                copy: "the Mac\u{2019}s copy", clipboard: "the VM\u{2019}s clipboard",
                menuClipboard: "the guest's clipboard")

        case (.askRefused, _):
            return askRefusedWording(
                headline: "Clipboard not fully copied from \(vm).", asker: "Something on this Mac",
                copy: "the VM\u{2019}s copy", clipboard: "this Mac\u{2019}s clipboard",
                menuClipboard: "this Mac's clipboard")

        case (.transferFailed, _), (.itemFailed(.failed), _), (.itemFailed(.changed), _), (.shortfall, _),
            (.dropStopped, _), (.sendFailed, _):
            return ClipboardTransferWording(
                headline: "Clipboard not pasted from \(vm).",
                message: "The transfer from the guest failed, so the paste didn\u{2019}t finish.",
                menuLine: "Clipboard: paste from the guest failed")

        case (.itemFailed(.unreadable(let entry)), _):
            let unread = entry.map { quoted($0) } ?? "what was copied"
            return ClipboardTransferWording(
                headline: "Clipboard not pasted from \(vm).",
                message: "The VM couldn\u{2019}t read \(unread), so the paste didn\u{2019}t finish.",
                menuLine: "Clipboard: the VM couldn't read the copy")

        case (.itemFailed(.unsupplied), _):
            return ClipboardTransferWording(
                headline: "Clipboard not pasted from \(vm).",
                message: "The VM could no longer supply what was copied, so the paste didn\u{2019}t finish.",
                menuLine: "Clipboard: the VM could no longer supply the copy")

        case (.itemFailed(.unwritable(let entry?)), _):
            return ClipboardTransferWording(
                headline: "Clipboard not pasted from \(vm).",
                message: "\(quoted(entry)) couldn\u{2019}t be saved on this Mac, so the paste didn\u{2019}t finish.",
                menuLine: "Clipboard: the paste couldn't be saved on this Mac")

        case (.itemFailed(.refused), _), (.itemFailed(.unwritable(nil)), _):
            return ClipboardTransferWording(
                headline: "Clipboard not pasted from \(vm).",
                message: "What was copied couldn\u{2019}t be saved on this Mac, so the paste didn\u{2019}t finish.",
                menuLine: "Clipboard: the paste couldn't be saved on this Mac")

        // A read of a clipboard leaves out only a file it cannot open or that is gone, the rest of its item offered.
        case (.itemsSkipped(let count), .copy):
            return ClipboardTransferWording(
                headline: "Clipboard partly copied from \(vm).",
                message: count == 1
                    ? "One copied file couldn\u{2019}t be read in the VM, so it wasn\u{2019}t sent to the Mac. Everything else was."
                    : "\(count) copied files couldn\u{2019}t be read in the VM, so they weren\u{2019}t sent to the Mac. Everything else was.",
                menuLine: "Clipboard: some files weren't copied from the guest")

        case (.itemsSkipped(let count), _):
            return ClipboardTransferWording(
                headline: "Clipboard partly copied to \(vm).",
                message: count == 1
                    ? "One copied file couldn\u{2019}t be read, so it wasn\u{2019}t sent to the VM. Everything else was."
                    : "\(count) copied files couldn\u{2019}t be read, so they weren\u{2019}t sent to the VM. Everything else was.",
                menuLine: "Clipboard: some files weren't forwarded")

        case (.itemsUnreadable, .copy):
            return ClipboardTransferWording(
                headline: "Clipboard not copied from \(vm).",
                message: "The guest couldn\u{2019}t read what was copied, so nothing was copied to the Mac.",
                menuLine: "Clipboard: the guest's copy couldn't be read")

        case (.itemsUnreadable, _):
            return ClipboardTransferWording(
                headline: "Clipboard not copied to \(vm).",
                message: "The copy couldn\u{2019}t be read, so nothing was sent to the VM.",
                menuLine: "Clipboard: the copy couldn't be read")
        }
    }

    /// The headline for a failure whose wording is the same whichever gesture
    /// asked for the bytes.
    private static func headline(for gesture: ClipboardTransferGesture, vm: String) -> String {
        switch gesture {
        case .copy: return "Clipboard not copied from \(vm)."
        case .forward: return "Clipboard not copied to \(vm)."
        case .drop: return "Files not copied to \(vm)."
        case .dragOut: return "Files not copied from \(vm)."
        case .paste: return "Clipboard not pasted from \(vm)."
        case .peerAsk: return "Clipboard not fully copied to \(vm)."
        }
    }

    /// The wording for something in the VM that asked for the Mac's copy and didn't get all of it: a paste there and
    /// any other app reading its clipboard ask alike, so neither is named.
    private static func peerAskWording(
        for failure: ClipboardTransferFailure, vm: String
    ) -> ClipboardTransferWording {
        let reason: String
        let menuLine: String
        switch failure {
        case .itemFailed(.changed(let entry)):
            return ClipboardTransferWording(
                headline: headline(for: .peerAsk, vm: vm),
                message:
                    "Something in the VM asked for \(entry.map { quoted($0) } ?? "a copied file"), which changed on this Mac after it was copied. Copy it again to paste it in the VM.",
                menuLine: "Clipboard: a file changed on this Mac after it was copied")
        case .sourceChanged:
            reason = "the Mac\u{2019}s clipboard changed before all of it was sent"
            menuLine = "Clipboard: the Mac's clipboard changed mid-copy"
        case .interrupted:
            reason = "clipboard sharing with the VM stopped before all of it was sent"
            menuLine = "Clipboard: copy to the guest stopped mid-transfer"
        case .diskFull:
            reason = "the VM ran out of disk space for it"
            menuLine = "Clipboard: the VM ran out of disk space"
        case .tooLarge(let limitBytes):
            reason =
                "what it asked for is over the \(ClipboardPasteLimit.displayLimit(limitBytes)) clipboard transfer limit"
            menuLine = "Clipboard: too large to copy to the guest"
        case .itemFailed(.unreadable(let entry)):
            reason = "this Mac couldn\u{2019}t read \(entry.map { quoted($0) } ?? "it")"
            menuLine = "Clipboard: this Mac couldn't read the copy"
        case .itemFailed(.unsupplied):
            reason = "this Mac could no longer supply it"
            menuLine = "Clipboard: this Mac could no longer supply the copy"
        case .itemFailed(.unwritable(let entry?)):
            reason = "the VM couldn\u{2019}t save \(quoted(entry))"
            menuLine = "Clipboard: the VM couldn't save the copy"
        case .itemFailed(.refused), .itemFailed(.unwritable(nil)):
            reason = "the VM couldn\u{2019}t save it"
            menuLine = "Clipboard: the VM couldn't save the copy"
        case .itemFailed(.failed), .timedOut, .transferFailed, .shortfall, .itemsSkipped, .itemsUnreadable,
            .sendFailed, .dropStopped, .nothingToCopy, .filesLeftOut, .filesNotPublished, .askRefused:
            reason = "the transfer to the VM failed"
            menuLine = "Clipboard: copy to the guest failed"
        }
        return ClipboardTransferWording(
            headline: headline(for: .peerAsk, vm: vm),
            message: "Something in the VM asked for the Mac\u{2019}s copy, and \(reason).", menuLine: menuLine)
    }

    /// The wording for a copy that `asker` asked `clipboard` for, which the clipboard did not take for a reason the
    /// receiving side does not know.
    private static func askRefusedWording(
        headline: String, asker: String, copy: String, clipboard: String, menuClipboard: String
    ) -> ClipboardTransferWording {
        ClipboardTransferWording(
            headline: headline, message: "\(asker) asked for \(copy), and \(clipboard) didn\u{2019}t take it.",
            menuLine: "Clipboard: \(menuClipboard) didn't take the copy")
    }

    /// The wording for files dragged out of the VM display that did not reach
    /// where they were dropped on this Mac, or that could not leave the guest.
    ///
    /// Says the drag did not finish rather than that nothing arrived: a
    /// destination asks for each item in turn, so other items may be there.
    private static func dragOutWording(
        for failure: ClipboardTransferFailure, vm: String
    ) -> ClipboardTransferWording {
        let message: String
        let menuLine: String
        switch failure {
        case .shortfall(let account):
            return shortfallWording(account, gesture: .dragOut, vm: vm)
        case .diskFull(let needed, let available):
            let detail = diskFullDetail(needed: needed, available: available)
            let base = "This Mac ran out of disk space receiving the files, so the drag didn\u{2019}t finish"
            message = detail.isEmpty ? "\(base)." : "\(base) (\(detail))."
            menuLine = "Drag: not enough disk space on this Mac"
        case .interrupted:
            message = "The files stopped transferring when the VM disconnected."
            menuLine = "Drag: the files didn't reach your Mac"
        case .timedOut:
            message = "The VM stopped sending the files, so the drag was called off."
            menuLine = "Drag: the VM stopped sending the files"
        case .tooLarge:
            message = "The drag holds more items than can be dragged out of the VM at once."
            menuLine = "Drag: too many items to drag out at once"
        case .transferFailed, .itemFailed, .itemsSkipped, .itemsUnreadable, .sendFailed, .dropStopped, .nothingToCopy,
            .filesLeftOut, .filesNotPublished, .askRefused, .sourceChanged:
            message = "The transfer from the VM failed, so the drag didn\u{2019}t finish."
            menuLine = "Drag: the files didn't reach your Mac"
        }
        return ClipboardTransferWording(
            headline: headline(for: .dragOut, vm: vm), message: message, menuLine: menuLine)
    }

    /// The wording for files dropped on the VM display that did not all reach
    /// the VM, or that could not leave this Mac.
    ///
    /// A failure that ends the drop says it did not finish rather than that
    /// nothing was saved: a drop that fails partway leaves the files it
    /// already moved into the guest, and a message claiming otherwise would send
    /// the user looking for something that is there.
    private static func dropWording(
        for failure: ClipboardTransferFailure, vm: String
    ) -> ClipboardTransferWording {
        let message: String
        let menuLine: String
        switch failure {
        case .shortfall(let account):
            return shortfallWording(account, gesture: .drop, vm: vm)
        case .diskFull:
            message = "The VM ran out of disk space, so the drop didn\u{2019}t finish."
            menuLine = "Drop: the VM ran out of disk space"
        case .itemFailed(.refused):
            message =
                "The guest agent isn\u{2019}t allowed to save in the VM\u{2019}s folder for dropped files, so the drop didn\u{2019}t finish."
            menuLine = "Drop: the VM's folder for dropped files is off limits"
        case .itemFailed(.unwritable(let entry?)):
            message = "The VM couldn\u{2019}t save \(quoted(entry)), so the drop didn\u{2019}t finish."
            menuLine = "Drop: the VM couldn't save a dropped item"
        case .tooLarge:
            message = "The drop holds more items than can be dropped on the VM at once."
            menuLine = "Drop: too many items to drop at once"
        case .interrupted(let fileCount):
            // The connection ending is all a drop observes: the VM stopping, the
            // agent quitting and the host letting go each end it the same way.
            let subject = fileCount == 1 ? "The file" : "The files"
            message = "\(subject) stopped transferring when the connection to the VM ended."
            menuLine = "Drop: the files didn't reach the VM"
        case .dropStopped(.turnedOff):
            message =
                "\u{201C}Drag and drop files\u{201D} was off in the VM\u{2019}s settings, so the drop didn\u{2019}t finish."
            menuLine = "Drop: \u{201C}Drag and drop files\u{201D} was off"
        case .dropStopped(.noAgent):
            message = "No guest agent in the VM was taking drops, so the drop didn\u{2019}t finish."
            menuLine = "Drop: no guest agent was taking drops"
        case .dropStopped(.movedToAnotherAgent):
            message = "Another guest agent in the VM took over drops, so the drop didn\u{2019}t finish."
            menuLine = "Drop: another guest agent took over drops"
        case .dropStopped(.noDropFolder):
            message = "The VM has no folder to save dropped files in, so the drop didn\u{2019}t finish."
            menuLine = "Drop: the VM has no folder for dropped files"
        case .timedOut:
            message = "The VM stopped taking the files, so the drop was called off."
            menuLine = "Drop: the VM stopped taking the files"
        case .itemsUnreadable:
            message = "Those items couldn\u{2019}t be read, so nothing was sent to the VM."
            menuLine = "Drop: the files didn't reach the VM"
        case .sendFailed:
            message = "The files couldn\u{2019}t be offered to the VM, so none were sent."
            menuLine = "Drop: the files didn't reach the VM"
        case .transferFailed, .itemFailed, .itemsSkipped, .nothingToCopy, .filesLeftOut, .filesNotPublished,
            .askRefused,
            .sourceChanged:
            message = "The drop didn\u{2019}t finish — some files may not have reached the VM."
            menuLine = "Drop: the files didn't reach the VM"
        }
        return ClipboardTransferWording(headline: headline(for: .drop, vm: vm), message: message, menuLine: menuLine)
    }

    /// The wording for a drop or a drag out whose items each landed or failed
    /// on their own: how many landed of how many, how many failed for each
    /// reason, and what helps when that is known.
    ///
    /// What the serving side couldn't read or supply is told from the
    /// gesture's side; what the landing side couldn't write is told as this
    /// Mac's, a drag out's, since a drop's account counts none of it.
    ///
    /// A refused write names a step only when another item of the drag
    /// landed in the folder it was refused in: that folder takes Kernova's
    /// writes, so the refusal was of those paths alone, and a drag of fewer
    /// items asks this Mac for fewer of them. A folder in the VM holds only
    /// items that are not promises, so a refused promise leaves out that hint.
    private static func shortfallWording(
        _ account: ItemAccount, gesture: ClipboardTransferGesture, vm: String
    ) -> ClipboardTransferWording {
        let dropped = gesture == .drop
        let lead: String
        if account.landed > 0 {
            let verb = account.landed == 1 ? "was" : "were"
            lead = "\(account.landed.formatted()) of the \(account.items.formatted()) items \(verb) copied."
        } else {
            lead =
                account.items == 1
                ? "The item wasn\u{2019}t copied." : "None of the \(account.items.formatted()) items were copied."
        }
        var sentences = [lead]
        let refused = account.refused == 1 ? "it" : "them"
        if account.refused > 0 {
            sentences.append(
                "This Mac didn\u{2019}t allow Kernova to save \(itemCount(account.refused)) where you dropped \(refused)."
            )
        }
        let (server, onServer) = dropped ? ("This Mac", "on this Mac") : ("The VM", "in the VM")
        sentences += sentence(
            for: account.unreadable, naming: { "\(server) couldn\u{2019}t read \($0)." },
            counting: { "\($0.capitalizedFirst) couldn\u{2019}t be read \(onServer)." })
        sentences += sentence(
            for: account.unwritable, naming: { "\($0) couldn\u{2019}t be written on this Mac." },
            counting: { "\($0.capitalizedFirst) couldn\u{2019}t be written on this Mac." })
        if account.unsupplied > 0 {
            sentences.append(
                dropped
                    ? "This Mac could no longer supply \(itemCount(account.unsupplied))."
                    : "An app in the VM didn\u{2019}t supply \(itemCount(account.unsupplied)).")
        }
        if account.failed > 0 {
            sentences.append("\(itemCount(account.failed).capitalizedFirst) failed to transfer.")
        }
        let stepHolds = account.refused > 0 && account.refusedBesideLanded
        if stepHolds {
            sentences.append(
                account.refusedPromise
                    ? "Drag fewer at a time."
                    : "Drag fewer at a time, or drag a folder that holds \(refused) \u{2014} a folder goes as one item."
            )
        }
        let noun = account.items == 1 ? "item" : "items"
        let copied = "\(account.landed.formatted()) of \(account.items.formatted()) \(noun) copied"
        let partly = dropped ? "Some files not copied to \(vm)." : "Some files not copied from \(vm)."
        return ClipboardTransferWording(
            headline: account.landed > 0 ? partly : headline(for: gesture, vm: vm),
            message: sentences.joined(separator: " "),
            menuLine: "\(dropped ? "Drop" : "Drag"): \(copied)" + (stepHolds ? "; drag fewer at a time" : ""))
    }

    /// The sentence for `items`, which failed for one reason: `naming` the quoted entry of one item that named
    /// it, else `counting` "one item" or how many; none for none.
    private static func sentence(
        for items: FailedItems, naming: (String) -> String, counting: (String) -> String
    ) -> [String] {
        switch items {
        case .none: []
        case .one(let entry?): [naming(quoted(entry))]
        case .one(nil): [counting(itemCount(1))]
        case .several(let count): [counting(itemCount(count))]
        }
    }

    /// `count` items, for the middle of a sentence: "one item", or the count.
    private static func itemCount(_ count: Int) -> String {
        count == 1 ? "one item" : "\(count.formatted()) items"
    }

    /// The needed and free byte counts a disk-full refusal knows, joined, or
    /// empty when it knows neither.
    private static func diskFullDetail(needed: UInt64?, available: Int64?) -> String {
        [
            needed.map { "\(DataFormatters.formatBytes($0)) needed" },
            available.map { "\(DataFormatters.formatBytes(UInt64(clamping: $0))) free" },
        ]
        .compactMap { $0 }
        .joined(separator: ", ")
    }

    private static func quoted(_ name: String) -> String { "\u{201C}\(name)\u{201D}" }

    /// `entry`'s path from its item, quoted.
    private static func quoted(_ entry: ItemEntry) -> String { quoted(entry.components.joined(separator: "/")) }
}

extension String {
    /// The string with its first character uppercased, for a phrase that
    /// begins a sentence.
    fileprivate var capitalizedFirst: String {
        guard let first else { return self }
        return first.uppercased() + dropFirst()
    }
}
