import Foundation

/// An import of a bundle outside the VMs directory whose read of that bundle
/// has not landed, kept in the library as a row of its own so the import is
/// in sight, and can be cancelled, however long another process's write
/// claim on the bundle holds the read back.
///
/// The read claims nothing: no identifier, name or destination is taken and
/// nothing is copied until it lands, so ending it leaves nothing behind. Its
/// landing removes the row and decides the import in one main-actor step.
///
/// It is no ``VMInstance``, so no VM verb, capability or menu command can
/// address it: what it offers is its cancel.
@MainActor
package final class PendingImport {
    package let id = UUID()
    package let sourceURL: URL

    private let run: @MainActor (PendingImport) async throws -> VMImportStart

    /// The read and its landing: what the import became, or why it became
    /// nothing — `CancellationError` once it was cancelled. Started when the
    /// import is made, on the main actor's next turn.
    private(set) lazy var landing: Task<VMImportStart, any Error> = Task {
        try await run(self)
    }

    /// Makes the import whose read and landing `run` performs, starting it.
    ///
    /// `run` begins on a later main-actor turn, so whatever registers the row
    /// in the same synchronous segment does so before it.
    init(sourceURL: URL, run: @escaping @MainActor (PendingImport) async throws -> VMImportStart) {
        self.sourceURL = sourceURL
        self.run = run
        _ = landing
    }

    /// The bundle's folder name: nothing in it has been read.
    package var name: String { sourceURL.deletingPathExtension().lastPathComponent }

    /// Ends the import: a read still waiting stops waiting, and a landing
    /// still to come decides nothing.
    package func cancel() {
        landing.cancel()
    }

    /// What the import became, awaited by a caller whose own cancellation,
    /// while the read waits, ends the import.
    func outcome() async throws -> VMImportStart {
        let landing = landing
        return try await withTaskCancellationHandler {
            try await landing.value
        } onCancel: {
            landing.cancel()
        }
    }

    /// What the row reads as where a VM's row states its status, and under
    /// the detail pane's spinner while it is selected.
    package static let statusText = PendingBundle.statusText

    /// What the row is waiting on, as far as Kernova can know it, as
    /// ``PendingBundle/toolTip`` states it for a bundle in the VMs folder.
    package static let toolTip =
        "Kernova has asked macOS to read this bundle to import it and is waiting to be let read it. "
        + "In general, macOS holds a read back while another app is writing to the same item."
}
