import Foundation
import KernovaKit
import KernovaTransferProgress

/// The one clipboard readout the app-level surfaces render across every VM, and
/// the routing behind the Cancel it carries.
///
/// Computed from the instances rather than kept in a registry: the report is a
/// per-VM value, so nothing has to be registered or unregistered as services
/// come and go.
@MainActor
package enum AppClipboardReadout {
    /// The report the single app-level bar shows for `instances`: every VM's
    /// running transfers, in readout order, and the most recent finished report
    /// that still has a bar to dwell on.
    ///
    /// A refusal has no bar — its surfaces are the notice popover and the
    /// dropdown's per-VM line.
    package static func report(for instances: [VMInstance]) -> ClipboardTransferReport {
        let reports = instances.map(\.clipboardTransferReport)
        return ClipboardTransferReport(
            running: reports.flatMap(\.running),
            finished: reports.compactMap(\.finished).filter { $0.finalSnapshot != nil }.max { $0.date < $1.date })
    }

    /// Stops the operation the readout on screen was rendered for, returning
    /// whether a VM claimed it.
    ///
    /// The identity comes off that readout, so the click reaches it through
    /// whichever VM owns it — never whatever happens to be newest by the time
    /// it lands.
    package static func cancel(_ id: ClipboardTransferOperationID, in instances: [VMInstance]) -> Bool {
        for instance in instances where instance.clipboardTransfers.cancel(id) { return true }
        return false
    }
}
