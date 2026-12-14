import AppKit
import KernovaCore

/// The "Revert to Snapshot" submenu, shared by the Virtual Machine menu and the
/// sidebar's context menu.
@MainActor
enum SnapshotRevertMenu {
    static let title = AppCommandTitle.revertToSnapshot

    /// Shown in place of the list when the VM has no snapshots, so the submenu
    /// is never empty and its parent reads as unavailable rather than broken.
    static let emptyTitle = "No Snapshots"

    /// The entries of `instance`'s submenu, newest snapshot first.
    ///
    /// Each is enabled by the revert gate the settings pane's Revert buttons
    /// take too, so a revert is never offered where it would only error.
    static func entries(for instance: VMInstance?, viewModel: VMLibraryViewModel) -> [VMCommandMenuEntry] {
        (instance?.snapshotManifest.ordered ?? []).map {
            let command = VMCommand.revertToSnapshot($0)
            return VMCommandMenuEntry(
                command: command, presentation: viewModel.menuPresentation(of: command, on: instance))
        }
    }

    /// Fills `menu` with one item per entry, over the capture date in secondary
    /// type, each reverting `instance`.
    ///
    /// Each title carries the trailing ellipsis of a command that opens a
    /// confirmation.
    static func rebuild(_ menu: NSMenu, for instance: VMInstance?, entries: [VMCommandMenuEntry]) {
        menu.removeAllItems()
        menu.autoenablesItems = false

        guard let instance, !entries.isEmpty else {
            let empty = NSMenuItem(title: emptyTitle, action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }

        for entry in entries {
            let item = NSMenuItem(
                invocation: VMCommandInvocation(entry.command, .vm(instance)), presentation: entry.presentation)
            if case .revertToSnapshot(let snapshot) = entry.command {
                item.attributedTitle = itemTitle(for: snapshot)
            }
            menu.addItem(item)
        }
    }

    /// Two lines: the snapshot's name, then its capture date in secondary type.
    static func itemTitle(for snapshot: VMSnapshot) -> NSAttributedString {
        let title = NSMutableAttributedString(
            string: "\(snapshot.name)\u{2026}\n",
            attributes: [.font: NSFont.menuFont(ofSize: 0)])
        title.append(
            NSAttributedString(
                string: SnapshotDateFormat.string(from: snapshot.createdAt),
                attributes: [
                    .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]))
        return title
    }
}
