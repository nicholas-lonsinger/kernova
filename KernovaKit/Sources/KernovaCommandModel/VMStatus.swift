import Foundation

/// What a VM is, as this copy of Kernova can know it — the status word of its
/// ``VMStateReport``. What Kernova is doing to the VM and what it owes it are
/// the report's other fields, never a status of their own.
///
/// The raw value is the name every automation surface reads; ``displayName``
/// is what a person reads.
public enum VMStatus: String, Codable, CaseIterable, Sendable {
    /// Nothing in memory, and no saved state to come back on.
    case stopped
    /// In the library but never booted: Start sets up its guest first.
    case initialBoot
    /// The last operation failed permanently, with nothing in memory.
    case failed
    /// Its memory lives in the bundle's save slot rather than in a session, so
    /// it survives quitting Kernova; resuming restores it.
    case suspended
    /// A session's guest is executing.
    case running
    /// A session's guest is paused with its memory held live.
    case paused
    /// Another running copy of Kernova holds it, so this copy cannot see what
    /// it is.
    case heldByAnotherCopy
    /// A create, clone or import is still writing its bundle.
    case preparing

    /// What a person reads for this status.
    public var displayName: String {
        switch self {
        case .stopped: "Stopped"
        case .initialBoot: "Initial Boot"
        case .failed: "Failed"
        case .suspended: "Suspended"
        case .running: "Running"
        case .paused: "Paused"
        case .heldByAnotherCopy: "In use by another copy of Kernova"
        case .preparing: "Preparing"
        }
    }

    /// This status as it reads after "is" in a sentence ("Tahoe is
    /// suspended.") — spelled out, since a label's case is not a sentence's
    /// ("Kernova" stays capitalized mid-sentence).
    public var phrase: String {
        switch self {
        case .stopped: "stopped"
        case .initialBoot: "not yet booted"
        case .failed: "stopped after a failure"
        case .suspended: "suspended"
        case .running: "running"
        case .paused: "paused"
        case .heldByAnotherCopy: "in use by another copy of Kernova"
        case .preparing: "preparing"
        }
    }

    /// The coarse state a VM in this status is in — the one rule relating the
    /// two: a session's guest, running or paused, is running; a saved state
    /// is suspended; anything else at rest is stopped.
    public var group: VMStateBucket {
        switch self {
        case .stopped, .initialBoot, .failed: .stopped
        case .suspended: .suspended
        case .running, .paused: .running
        case .heldByAnotherCopy: .heldByAnotherCopy
        case .preparing: .preparing
        }
    }
}
