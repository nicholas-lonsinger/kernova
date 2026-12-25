import Foundation
import KernovaCommandModel

/// A way out of a failure that a caller performs by acting on the app's own
/// model, offered as data rather than as a presenter call.
package enum CommandRecovery: Sendable, Equatable {
    /// A start or resume failed on one attachment. Removing that entry (the
    /// file or folder is untouched) and starting again is the offered way out.
    case removeStartFailedAttachment(StartFailedAttachment)

    /// How this recovery names itself to a caller that cannot hold the object
    /// it acts on.
    var dto: CommandRecoveryDTO {
        switch self {
        case .removeStartFailedAttachment(let failure):
            .removeStartFailedAttachment(id: failure.id, label: failure.label)
        }
    }
}

/// Why a command did not run, or did not do all it was asked, in the one
/// vocabulary every front door inherits.
///
/// Each case is a refusal a surface renders in its own idiom — an AppKit alert
/// in process, a ``CommandErrorDTO`` on the wire. The mapping belongs to each
/// transport; the vocabulary lives here.
package enum CommandError: Error, Sendable, Equatable {
    /// No VM answers to the selector.
    case notFound(VMSelector)
    /// The VM answered; something the verb named on it did not — a snapshot,
    /// an attachment. The string names what was looked for, in the words the
    /// user reads.
    case itemNotFound(vm: VMSummary, item: String)
    /// Something the verb named on the host did not answer — a USB accessory
    /// macOS has not assigned to Kernova. The host-scoped sibling of
    /// ``itemNotFound(vm:item:)``, for the same reason
    /// ``unsupportedByBuild(capability:)`` is one: naming a VM would describe
    /// something the caller never asked about.
    case itemNotFoundOnHost(item: String)
    /// The state admission decided this verb against does not admit it;
    /// `standing` is that state as it reads after "is"
    /// (``VMLifecycle/refusalStanding(heldByAnotherCopy:)``), `allowed`
    /// names the verbs the VM admits now, `settings` the assignments a
    /// refused `setConfiguration` would have made, and `processEnd` how to
    /// end the VM's process while that state is a Force Stop waiting on it.
    case invalidState(
        vm: VMSummary, standing: String, allowed: [VMVerb], settings: [ConfigurationEntry] = [],
        processEnd: VMProcessEndInstruction? = nil)
    /// The state admission decided this verb against, which `standing`
    /// reads as after "is", takes this verb, but not this change of it: only
    /// a stopped VM takes `change`.
    case changeTakesStoppedVM(vm: VMSummary, standing: String, change: StoppedVMChange)
    /// The VM has work in flight that this verb would race; `processEnd` is
    /// how to end the VM's process while that work is a Force Stop waiting on
    /// it.
    case busy(vm: VMSummary, operation: String, processEnd: VMProcessEndInstruction? = nil)
    /// Another running copy of Kernova holds the VM.
    case heldByAnotherCopy(vm: VMSummary)
    /// The verb is destructive and no consent was supplied.
    case confirmationRequired(ConfirmationPrompt)
    /// The start would spend the one boot macOS creates a guest account on, and
    /// the caller answered nothing about that account.
    case guestAccountPasswordRequired(GuestAccountPrompt)
    /// An argument named something the verb does not offer — a configuration
    /// key that is not in the keyspace — or carried a value it cannot use.
    /// The string is the whole refusal, in the words the user reads.
    case invalidArgument(String)
    /// The VM's current state refuses the verb until a step of its own is
    /// taken first; `offering` is what the message names besides the routes
    /// that the app can take.
    case stepRequired(StepRequirement, offering: [ErrorAlertStep] = [])
    /// This build, guest, or configuration cannot do what was asked.
    case unsupported(capability: String)
    /// This build cannot do what was asked: the cause is the build, whatever
    /// VM the verb named.
    case unsupportedByBuild(capability: String)
    /// This Mac's macOS predates `minimumVersion`, the first that carries what
    /// was asked: the cause is the host, whatever VM the verb named.
    case unsupportedByMacOS(capability: String, minimumVersion: Int)
    /// Running the VM would put two guests on one identity.
    case conflict(vm: VMSummary, with: VMSummary, reason: ConflictReason)
    /// The app is quitting, and takes nothing new on.
    case terminating
    /// The guest had not powered off `seconds` after the shutdown request, so
    /// the verb stopped waiting and left the VM as it was; `processEnd` is how
    /// to end the VM's process when the request was a Force Stop still waiting
    /// on it.
    case timedOut(
        vm: VMSummary, verb: VMVerb, seconds: TimeInterval, processEnd: VMProcessEndInstruction? = nil)
    /// A wait for `condition` ended, as `ending` says, without `vm` meeting it.
    case waitEnded(vm: VMSummary, condition: WaitCondition, ending: WaitEnding)
    /// The verb ran and did not complete; `recovery` is what the caller can do
    /// about it, and `offering` the steps the message names that the app can
    /// take.
    case operationFailed(
        verb: VMVerb, message: String, recovery: CommandRecovery? = nil, offering: [ErrorAlertStep] = [])
    /// The verb's settings write did not land, and the library has already
    /// told the user (``VMLibrary/SettingsWrite/notSaved(_:)``), so the app
    /// shows nothing more. It crosses a wire as the verb that ran and did not
    /// complete, whose caller has had no word of it.
    case settingsNotSaved(verb: VMVerb, message: String)
    /// The verb removed what it was mainly asked to, and the files it names
    /// stayed.
    case filesKept(FilesKept)
    /// A graceful stop the guest's agents took that did not take the guest
    /// down, or one Kernova can't tell the fate of — about the session it was
    /// asked of, so a surface stops showing it once that session ends. It
    /// crosses a wire as the stop that ran and did not complete.
    case shutdownNotCarriedOut(GuestShutdownNotCarriedOut)
    /// The boot a restart owed to its session's end was withdrawn before that
    /// session ended — by another end someone asked for, from any door, or by
    /// Cancel Restart (``VMFollowUp/Scope/afterSession(_:)``). It crosses a
    /// wire as the restart that ran and did not complete, so a caller waiting
    /// on the restart is told; the app's own Restart, whose user asked for
    /// the withdrawal since, is not.
    case restartWithdrawn(vm: VMSummary, VMRestartWithdrawn)
    /// A revert that put the snapshot's files in place and could not resume
    /// `vm`'s guest from them, `message` saying how: the resume failed, not
    /// the revert. It crosses a wire as the revert that ran and did not
    /// complete.
    case revertNotResumed(vm: VMSummary, message: String)
}

extension CommandError {
    /// macOS turned a quit away without asking Kernova.
    static let quitRefused = CommandError.operationFailed(
        verb: .quit,
        message:
            "macOS did not let Kernova quit. Kernova is still running, and its virtual machines are as they were.")

    /// `error` as a verb that ran and did not complete, told by its
    /// description, offering the steps that names.
    static func failed(
        verb: VMVerb, error: any Error, recovery: CommandRecovery? = nil
    ) -> CommandError {
        .operationFailed(
            verb: verb, message: error.localizedDescription, recovery: recovery,
            offering: (error as? any StepNamingError)?.offeredSteps ?? [])
    }

    /// The failure of `verb` on a config file Kernova can't read, told by
    /// `message`, which ends by sending the user to the config check — and the
    /// app offers that check beside it.
    static func unreadableConfigFile(verb: VMVerb, message: String) -> CommandError {
        .operationFailed(verb: verb, message: message, offering: [.checkConfigFiles])
    }

    /// What a surface tells the user, in one sentence per fact, naming verbs
    /// in `vocabulary` — the surface's own.
    package func message(in vocabulary: VMVerbVocabulary) -> String { dto.message(in: vocabulary) }

    /// What a verb that ran and did not complete says about it, in the words
    /// the failure carries, which name no verb; `nil` for a refusal.
    var operationFailureMessage: String? {
        guard case .operationFailed(_, let message, _) = dto else { return nil }
        return message
    }

    /// The steps this failure carries; a conflict's, a revert's resume and an
    /// unconfirmed shutdown's are read from their data where they are
    /// presented (``VMLibraryViewModel/steps(offeredBy:)``).
    package var offeredSteps: [ErrorAlertStep] {
        switch self {
        case .stepRequired(_, let steps), .operationFailed(_, _, _, let steps): steps
        default: []
        }
    }

    /// The confirmation this refusal is asking for, or `nil` when it is not a
    /// consent refusal.
    var confirmationPrompt: ConfirmationPrompt? {
        guard case .confirmationRequired(let prompt) = self else { return nil }
        return prompt
    }

    /// The step this refusal needs taken first, or `nil` when it needs none.
    var stepRequirement: StepRequirement? {
        guard case .stepRequired(let requirement, _) = self else { return nil }
        return requirement
    }

    /// The guest account this refusal is asking about, or `nil` when it is not
    /// asking about one.
    var guestAccountPrompt: GuestAccountPrompt? {
        guard case .guestAccountPasswordRequired(let prompt) = self else { return nil }
        return prompt
    }

    /// This failure as it crosses a wire.
    var dto: CommandErrorDTO {
        switch self {
        case .notFound(let selector):
            .notFound(selector: selector)
        case .itemNotFound(let vm, let item):
            .itemNotFound(vm: vm, item: item)
        case .itemNotFoundOnHost(let item):
            .itemNotFoundOnHost(item: item)
        case .invalidState(let vm, let standing, let allowed, let settings, let processEnd):
            .invalidState(vm: vm, standing: standing, allowed: allowed, settings: settings, processEnd: processEnd)
        case .changeTakesStoppedVM(let vm, let standing, let change):
            .changeTakesStoppedVM(vm: vm, standing: standing, change: change)
        case .busy(let vm, let operation, let processEnd):
            .busy(vm: vm, operation: operation, processEnd: processEnd)
        case .heldByAnotherCopy(let vm):
            .heldByAnotherCopy(vm: vm)
        case .confirmationRequired(let prompt):
            .confirmationRequired(prompt: prompt)
        case .guestAccountPasswordRequired(let prompt):
            .guestAccountPasswordRequired(prompt: prompt)
        case .invalidArgument(let message):
            .invalidArgument(message: message)
        case .stepRequired(let requirement, _):
            .stepRequired(requirement: requirement)
        case .unsupported(let capability):
            .unsupported(capability: capability)
        case .unsupportedByBuild(let capability):
            .unsupportedByBuild(capability: capability)
        case .unsupportedByMacOS(let capability, let minimumVersion):
            .unsupportedByMacOS(capability: capability, minimumVersion: minimumVersion)
        case .conflict(let vm, let other, let reason):
            .conflict(vm: vm, with: other, reason: reason)
        case .terminating:
            .terminating
        case .timedOut(let vm, let verb, let seconds, let processEnd):
            .timedOut(vm: vm, verb: verb, seconds: seconds, processEnd: processEnd)
        case .waitEnded(let vm, let condition, let ending):
            .waitEnded(vm: vm, condition: condition, ending: ending)
        case .operationFailed(let verb, let message, let recovery, _):
            .operationFailed(verb: verb, message: message, recovery: recovery?.dto)
        case .settingsNotSaved(let verb, let message):
            .operationFailed(verb: verb, message: message, recovery: nil)
        case .filesKept(let kept):
            .filesKept(kept)
        case .shutdownNotCarriedOut(let failure):
            .operationFailed(verb: .stop, message: failure.errorDescription ?? "", recovery: nil)
        case .restartWithdrawn(let vm, let withdrawal):
            .operationFailed(
                verb: .restart, message: Self.restartWithdrawnMessage(vm.name, withdrawal), recovery: nil)
        case .revertNotResumed(_, let message):
            .operationFailed(verb: .revertToSnapshot, message: message, recovery: nil)
        }
    }

    /// What a restart caller reads once its boot was withdrawn: what did it,
    /// in words that name no verb.
    static func restartWithdrawnMessage(_ name: String, _ withdrawal: VMRestartWithdrawn) -> String {
        let vm = "\u{201C}\(name)\u{201D}"
        return switch withdrawal {
        case .superseded(by: .stop): "Stopping \(vm) cancelled its restart."
        case .superseded(by: .suspend): "Suspending \(vm) cancelled its restart."
        case .superseded(by: .revert): "Reverting \(vm) to a snapshot cancelled its restart."
        case .cancelled: "The restart of \(vm) was cancelled."
        }
    }
}

extension CommandError: StepNamingError {}

/// What Foundation's `localizedDescription` reads, in the app's own words: it
/// takes no parameter to say which surface is speaking, and every other
/// surface words a refusal through ``CommandError/message(in:)``.
extension CommandError: LocalizedError {
    package var errorDescription: String? { message(in: .app) }
}
