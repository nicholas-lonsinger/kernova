import Foundation
import KernovaAgentCore
import KernovaCommandModel

/// A graceful stop the guest's agents took that did not take the guest down,
/// or one Kernova can't tell the fate of: a fact about the session it was
/// asked of, which ends with that session.
package struct GuestShutdownNotCarriedOut: LocalizedError, Equatable, Sendable {
    /// How the shutdown ended.
    package enum Reason: Equatable, Sendable {
        /// These apps stopped it.
        case blocked([AppValue])
        /// A user in the guest cancelled it.
        case cancelledInGuest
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
        case .blocked, .cancelledInGuest, .failed: "\u{201C}\(vmName)\u{201D} Didn\u{2019}t Shut Down"
        case .indeterminate: "Couldn\u{2019}t Confirm That \u{201C}\(vmName)\u{201D} Is Shutting Down"
        }
    }

    /// Whether the guest may still be up with nothing under way to take it
    /// down, so a force stop is the way on: ``errorDescription`` names it, and
    /// an alert offers it.
    package var offersForceStop: Bool {
        switch reason {
        case .blocked, .indeterminate: true
        case .cancelledInGuest, .failed: false
        }
    }

    package var errorDescription: String? {
        let account =
            switch reason {
            case .blocked(let apps):
                Self.blockers(apps)
            case .cancelledInGuest:
                "Shutting down was cancelled inside \u{201C}\(vmName)\u{201D}."
            case .failed(let error):
                "\u{201C}\(vmName)\u{201D} couldn\u{2019}t shut down"
                    + (error.posixErrno == 0 ? "" : ": \(String(cString: strerror(error.posixErrno)))") + "."
            case .indeterminate:
                "Kernova can\u{2019}t tell whether \u{201C}\(vmName)\u{201D} is shutting down."
            }
        return offersForceStop ? "\(account) \(StopDisposition.forceStopRemedy)" : account
    }

    /// The sentence naming the apps that blocked the shutdown.
    private static func blockers(_ apps: [AppValue]) -> String {
        let names = apps.map { $0.displayName.isEmpty ? $0.identifier : $0.displayName }.filter { !$0.isEmpty }
        guard !names.isEmpty else { return "An app is blocking it." }
        let list = ListFormatter.localizedString(byJoining: names)
        return "\(list) \(names.count == 1 ? "is" : "are") blocking it."
    }
}
