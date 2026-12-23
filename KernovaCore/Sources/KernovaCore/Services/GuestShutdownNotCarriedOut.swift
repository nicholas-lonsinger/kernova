import Foundation
import KernovaAgentCore
import KernovaCommandModel

/// A graceful stop the guest's agents took that did not take the guest down,
/// or one Kernova can't tell the fate of: a fact about the session it was
/// asked of, which ends with that session.
package struct GuestShutdownNotCarriedOut: LocalizedError, Equatable, Sendable {
    /// How the shutdown ended.
    package enum Reason: Equatable, Sendable {
        /// The guest's OS gave up after taking it.
        case failed(WireError)
        /// Kernova can't tell whether the guest is going down.
        case indeterminate
    }

    let vmName: String
    /// The session the stop was asked of.
    package let session: UUID
    let reason: Reason

    /// What its alert is headed with: what became of the shutdown, which the
    /// Stop or Restart that asked for it can't say.
    package var heading: String {
        switch reason {
        case .failed: "\u{201C}\(vmName)\u{201D} Didn\u{2019}t Shut Down"
        case .indeterminate: "Couldn\u{2019}t Confirm That \u{201C}\(vmName)\u{201D} Is Shutting Down"
        }
    }

    /// Whether the guest may still be up with nothing under way to take it
    /// down, so a force stop is the way on: ``errorDescription`` names it, and
    /// an alert offers it.
    package var offersForceStop: Bool {
        switch reason {
        case .indeterminate: true
        case .failed: false
        }
    }

    package var errorDescription: String? {
        let account =
            switch reason {
            case .failed(let error):
                "\u{201C}\(vmName)\u{201D} couldn\u{2019}t shut down"
                    + (error.posixErrno == 0 ? "" : ": \(String(cString: strerror(error.posixErrno)))") + "."
            case .indeterminate:
                "Kernova can\u{2019}t tell whether \u{201C}\(vmName)\u{201D} is shutting down."
            }
        return offersForceStop ? "\(account) \(StopDisposition.forceStopRemedy)" : account
    }
}
