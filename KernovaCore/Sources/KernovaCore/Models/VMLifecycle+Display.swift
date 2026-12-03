import Foundation
import KernovaCommandModel

/// What the display reads of a VM — the pane its detail routes to, whether a
/// display is shown, whether an operation covers it — as one pure projection
/// of the stored ``VMLifecycle``. What every surface says of the VM's state is
/// its ``VMStateReport``. Admission decides on the facts, and reads
/// ``hasActiveDisplay`` only for the affordances that open a shown display.
extension VMLifecycle {
    /// What the detail pane routes on.
    package enum Shown: Equatable {
        /// An operation of `kind` — the holder, a Force Stop's while one
        /// terminates its session — that takes the detail pane while it holds
        /// the VM, with a session in memory or not.
        case operation(kind: VMOperationKind, hasSession: Bool)
        /// Where the VM stands, whatever operation holds it: an operation
        /// that takes no pane of its own leaves the VM's own, so a USB attach
        /// or a media reconcile never moves the pane.
        case standing(Standing)
    }

    package var shown: Shown {
        if let holder, holder.declaration.pane == .own {
            return .operation(kind: holder, hasSession: sessionID != nil)
        }
        return .standing(standing)
    }

    /// Whether the VM has a display a backing view should present — through
    /// a stop pending on the session too (``VMSessionStop``), up to the
    /// session's end.
    package var hasActiveDisplay: Bool {
        if let holder {
            switch holder.declaration.display {
            case .shown: return true
            case .hidden: return false
            case .base: break
            }
        }
        switch standing {
        case .live, .rests(.suspended): return true
        case .rests(.stopped), .rests(.initialBoot), .rests(.failed), .removed: return false
        }
    }

    /// Whether a window showing the VM's display has a session to show: one
    /// is in memory, or the operation holding the VM ends with one running —
    /// a start, a restore, a guest setup, or a revert that resumes.
    package var hasSessionToShow: Bool {
        if sessionID != nil { return true }
        guard case .bringUp(let kind)? = operation?.kind else { return false }
        return kind.runsGuest
    }

    /// Whether the operation holding the VM covers its display while it
    /// runs: one whose own display is shown.
    package var operationCoversDisplay: Bool {
        holder?.declaration.display == .shown
    }
}
