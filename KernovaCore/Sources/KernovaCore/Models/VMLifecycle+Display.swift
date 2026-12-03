import Foundation
import KernovaCommandModel

/// What a surface shows of a VM — its status word, the pane its detail
/// routes to, whether a display is shown, its coarse state — as one pure
/// projection of the stored ``VMLifecycle``. Behavior reads the facts on
/// ``VMLifecycle``, never these; admission reads ``hasActiveDisplay`` only
/// for the affordances that open a shown display.
extension VMLifecycle {
    /// What a surface shows the VM as.
    package enum Shown: Equatable {
        /// An operation showing `status`, its own: of `kind` — the holder, a
        /// Force Stop's while one terminates its session — with a session in
        /// memory or not.
        case operation(VMStatus, kind: VMOperationKind, hasSession: Bool)
        /// Where the VM stands, whatever operation holds it: an operation
        /// that shows no status of its own presents the VM as it stands, so
        /// a USB attach or a media reconcile never changes what the user
        /// sees.
        case standing(Standing)
    }

    package var shown: Shown {
        if let holder, case .shows(let status) = holder.declaration.status {
            return .operation(status, kind: holder, hasSession: sessionID != nil)
        }
        return .standing(standing)
    }

    /// The vocabulary every automation surface and every label reads.
    package var status: VMStatus {
        switch shown {
        case .operation(let status, _, _): return status
        case .standing(.rests(.stopped)), .standing(.removed): return .stopped
        case .standing(.rests(.initialBoot)): return .initialBoot
        case .standing(.rests(.failed)): return .error
        case .standing(.rests(.suspended)): return .suspended
        case .standing(.live(let session)): return session.guest == .paused ? .paused : .running
        }
    }

    /// The permanent-failure message of a VM settled failed, or `nil`.
    package var errorMessage: String? {
        guard operation == nil, case .rests(.failed(let message)) = standing else { return nil }
        return message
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

    /// The coarse state the VM is in: running while a session is in memory,
    /// otherwise wherever it stands.
    ///
    /// Liveness rather than ``status``: a status names an operation, and a
    /// cold snapshot capture or a revert that does not resume shows its own
    /// while no session is in memory.
    var stateBucket: VMStateBucket {
        if sessionID != nil { return .running }
        switch standing {
        case .rests(.suspended): return .suspended
        case .rests(.stopped), .rests(.initialBoot), .rests(.failed), .removed: return .stopped
        case .live: return .running
        }
    }
}
