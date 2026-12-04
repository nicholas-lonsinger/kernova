import Foundation
import KernovaCommandModel

/// How a verb of this VM that ran and failed is told — the one wording the
/// failure it records (``VMLifecycle/failure``), the alert and a wait it ends
/// all carry.
extension VMInstance {
    /// The failure an operation run for `verb` on this VM records as it ends
    /// with `error`, worded as `verb`'s caller is told it — `nil` for a
    /// cancel, which nobody's attempt failed by, and for a refusal, after
    /// which nothing about the VM moved.
    func failure(of verb: VMFailingVerb, endingWith error: any Error) -> VMFailure? {
        guard !(error is CancellationError), !(error is VMAdmissionRefusal) else { return nil }
        return VMFailure(
            VMFailureReport(
                kind: verb.failureKind, title: "\(heading(of: verb.verb)) Failed",
                message: explainedFailure(of: error, verb: verb.verb) ?? error.localizedDescription))
    }

    /// What a `verb` of this VM that ran and failed with `error` is told
    /// where Kernova names its cause better than the error does —
    /// Virtualization's cap on running VMs — or `nil` where the error's own
    /// description is the right surface.
    func explainedFailure(of error: any Error, verb: VMVerb) -> String? {
        guard VirtualizationFailure.isVirtualMachineLimitExceeded(error) else { return nil }
        // The message names the control the user clicked: a resumed
        // download's button says "Resume Download".
        let control = verb == .resume ? AppCommandTitle.resume : startAction.label
        return switch configuration.guestOS {
        case .macOS:
            "macOS allows at most two macOS virtual machines to run at once. Stop another macOS VM, then click \(control) to try again."
        case .linux:
            "The limit on running virtual machines has been reached. Stop another virtual machine, then click \(control) to try again."
        }
    }

    /// What a heading calls `verb` of this VM: Resume and Suspend by name,
    /// and any other by the operation its start control performs — Start,
    /// Install or Download.
    private func heading(of verb: VMVerb) -> String {
        switch verb {
        case .resume: AppCommandTitle.resume
        case .suspend: AppCommandTitle.suspend
        default: startAction.operationName
        }
    }
}
