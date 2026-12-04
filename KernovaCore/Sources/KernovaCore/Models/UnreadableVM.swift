import Foundation

/// A bundle in the VMs directory whose files Kernova can't read, kept in the
/// library as a row of its own so it stays in sight with its way out.
///
/// It is no ``VMInstance``, so no VM verb, capability or menu command can
/// address it: what it offers is the config check, Show in Finder, and a move
/// of the whole bundle to the Trash.
@MainActor
package final class UnreadableVM {
    /// ``LibraryEntry/bundleRowID(for:)``.
    let id: UUID
    package let bundleURL: URL
    /// The file that kept the bundle out, as the read found it.
    let file: UnreadableConfigFile
    /// ``UnreadableBundle/vmID``.
    let vmID: UUID?

    init(_ bundle: UnreadableBundle) {
        self.id = LibraryEntry.bundleRowID(for: bundle.url)
        self.bundleURL = bundle.url
        self.file = bundle.file
        self.vmID = bundle.vmID
    }

    /// The VM's name where its configuration gives one, else its bundle's
    /// folder name.
    package var name: String { file.owner.title }

    /// What the row reads as where a VM's row states its status.
    static let statusText = "Can\u{2019}t Be Read"

    /// Why the row is unreadable, and where to go about it.
    package var toolTip: String {
        file.statement(after: "Kernova can\u{2019}t read this virtual machine\u{2019}s settings") + " "
            + UnreadableConfigFile.reviewPrompt(fileCount: 1)
    }
}

/// A bundle a read could not take, as it crosses back from the reading task.
struct UnreadableBundle: Sendable, Equatable {
    let url: URL
    let file: UnreadableConfigFile
    /// The identifier the bundle's `config.json` gives its VM, read as an
    /// import admits the file; `nil` when that refuses it.
    let vmID: UUID?
}

/// A bundle in the VMs directory whose read has not landed, kept in the
/// library as a row of its own so it is in sight while the read waits —
/// however long another process's write claim on the bundle holds it.
///
/// It is no ``VMInstance``, so no VM verb, capability or menu command can
/// address it: what it offers is Show in Finder.
@MainActor
package final class PendingBundle {
    /// ``LibraryEntry/bundleRowID(for:)``.
    let id: UUID
    package let bundleURL: URL

    init(url: URL) {
        self.id = LibraryEntry.bundleRowID(for: url)
        self.bundleURL = url
    }

    /// The bundle's folder name: nothing in it has been read.
    package var name: String { bundleURL.deletingPathExtension().lastPathComponent }

    /// What the row reads as where a VM's row states its status, and under
    /// the detail pane's spinner while it is selected.
    package static let statusText = "Reading\u{2026}"

    /// What the row is waiting on, as far as Kernova can know it: it asked
    /// macOS to read the bundle and has not been let read it yet
    /// (``readWaitReason``).
    package static let toolTip =
        "Kernova has asked macOS to read this bundle and is waiting to be let read it. " + readWaitReason

    /// Why a read can wait: `NSFileCoordinator.h`'s "In general a coordinated
    /// reader waits for a coordinated writer of the same item", at its
    /// strength.
    static let readWaitReason = "In general, macOS holds a read back while another app is writing to the same item."
}
