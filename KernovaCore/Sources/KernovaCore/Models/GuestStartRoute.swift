import Foundation

/// How a start reached the guest — the bring-up admission chose, reported so
/// no caller has to predict it.
///
/// A restore consumes the save file, so once the start is over nothing
/// distinguishes the three; the start that took the branch is the only thing
/// that can say which it was.
package enum GuestStartRoute: Equatable, Sendable {
    /// Booted the guest from its disks.
    case coldBoot
    /// The cold boot a Recovery start performs, carrying that start's caveat:
    /// only a macOS guest comes up in Recovery.
    case recoveryBoot
    /// Restored the guest from the bundle's suspend slot, continuing the session
    /// saved there.
    case restoredSavedState

    /// The route `kind` takes.
    package init(_ kind: VMGuestStartKind) {
        switch kind {
        case .starting(let recovery): self = recovery ? .recoveryBoot : .coldBoot
        case .restoringSavedState: self = .restoredSavedState
        }
    }

    /// Whether this route carries the guest's provisioning options, which
    /// `MacOSGuestProvisioning.macOSStartOptions(bootIntoRecovery:guestOS:provisioning:)`
    /// states only one of the three can.
    package var deliversGuestProvisioning: Bool { self == .coldBoot }
}
