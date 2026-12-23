import AppIntents
import Foundation
import KernovaCommandModel

struct StartVMIntent: ConsentingIntent {
    static let title: LocalizedStringResource = "Start Virtual Machine"
    // A machine that still owes guest setup does not boot here: `start`
    // dispatches the install or image download and returns, so this action
    // reports before the setup it began has finished, and says so.
    static let description: IntentDescription? = IntentDescription(
        "Starts a virtual machine, or begins the guest setup one still owes — which carries on after this reports. Confirm Before Starting asks before starting it beside an active virtual machine with the same machine ID, where Kernova’s Settings allow starting one anyway.",
        categoryName: "Virtual Machines")

    @Parameter(title: "Virtual Machine")
    var vm: VMEntity

    @Parameter(title: "Start in Recovery Mode", default: false)
    var recovery: Bool

    @Parameter(title: "Confirm Before Starting", default: true)
    var confirmsFirst: Bool

    @Dependency private var gateway: VMIntentGateway

    static var parameterSummary: some ParameterSummary {
        Summary("Start \(\.$vm)") {
            \.$recovery
            \.$confirmsFirst
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await runWithConsent { consent in
            try await gateway.start(vm.id, recovery: recovery, consent: consent)
        }
        return .result()
    }
}

struct StopVMIntent: ConsentingIntent {
    static let title: LocalizedStringResource = "Stop Virtual Machine"
    static let description: IntentDescription? = IntentDescription(
        "Stops a virtual machine. A Normal or Anyway stop finishes once the guest has been asked to shut down, which it answers its own way; with Give Up After, the action then waits for the guest’s session to end, by the shutdown or anything else, and fails, leaving the virtual machine as it is, if it hasn’t within that time. A Force stop finishes once the termination has finished. With Give Up After, or Force, it finishes before an Ephemeral virtual machine’s return to its baseline, which follows: its Operation reads Reverting to Baseline until it is back, and its State then reads Stopped, or Suspended on a baseline taken while it ran. Wait for Virtual Machine’s Is Stopped is met once it is back Stopped; back Suspended, it is not, and the wait runs until it gives up. A start meanwhile waits for the return. A suspended virtual machine’s stop discards its saved state instead, an Ephemeral one’s by returning to its baseline, and finishes once that is done. Confirm Before Stopping asks before a method that loses anything in the guest that isn’t saved to disk.",
        categoryName: "Virtual Machines")

    @Parameter(title: "Virtual Machine")
    var vm: VMEntity

    @Parameter(title: "Stop Method", default: .graceful)
    var method: VMStopMethod

    @Parameter(title: "Give Up After", defaultUnit: .seconds, supportsNegativeNumbers: false)
    var giveUpAfter: Measurement<UnitDuration>?

    @Parameter(title: "Confirm Before Stopping", default: true)
    var confirmsFirst: Bool

    @Dependency private var gateway: VMIntentGateway

    static var parameterSummary: some ParameterSummary {
        Summary("Stop \(\.$vm)") {
            \.$method
            \.$giveUpAfter
            \.$confirmsFirst
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await runWithConsent { consent in
            try await gateway.stop(
                vm.id, disposition: method.disposition, consent: consent,
                givingUpAfter: giveUpAfter?.converted(to: .seconds).value)
        }
        return .result()
    }
}

struct PauseVMIntent: AppIntent {
    static let title: LocalizedStringResource = "Pause Virtual Machine"
    static let description: IntentDescription? = IntentDescription(
        "Suspends the guest's execution in place, leaving it in memory.",
        categoryName: "Virtual Machines")

    @Parameter(title: "Virtual Machine")
    var vm: VMEntity

    @Dependency private var gateway: VMIntentGateway

    static var parameterSummary: some ParameterSummary {
        Summary("Pause \(\.$vm)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await gateway.pause(vm.id)
        return .result()
    }
}

struct ResumeVMIntent: ConsentingIntent {
    static let title: LocalizedStringResource = "Resume Virtual Machine"
    static let description: IntentDescription? = IntentDescription(
        "Lets a paused guest run again, or reads a suspended session back. Confirm Before Resuming asks before resuming it beside an active virtual machine with the same machine ID, where Kernova’s Settings allow starting one anyway.",
        categoryName: "Virtual Machines")

    @Parameter(title: "Virtual Machine")
    var vm: VMEntity

    @Parameter(title: "Confirm Before Resuming", default: true)
    var confirmsFirst: Bool

    @Dependency private var gateway: VMIntentGateway

    static var parameterSummary: some ParameterSummary {
        Summary("Resume \(\.$vm)") {
            \.$confirmsFirst
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await runWithConsent { consent in
            try await gateway.resume(vm.id, consent: consent)
        }
        return .result()
    }
}

struct SuspendVMIntent: AppIntent {
    static let title: LocalizedStringResource = "Suspend Virtual Machine"
    static let description: IntentDescription? = IntentDescription(
        "Saves the running guest to disk so a later start picks the session up where it stopped.",
        categoryName: "Virtual Machines")

    @Parameter(title: "Virtual Machine")
    var vm: VMEntity

    @Dependency private var gateway: VMIntentGateway

    static var parameterSummary: some ParameterSummary {
        Summary("Suspend \(\.$vm)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await gateway.suspend(vm.id)
        return .result()
    }
}

struct RestartVMIntent: ConsentingIntent {
    static let title: LocalizedStringResource = "Restart Virtual Machine"
    static let description: IntentDescription? = IntentDescription(
        "Takes the guest down, starts it again once its session has ended, and finishes once that start has completed. Give Up After limits how long the action waits for the session to end: a guest still up by then is not started again. Cancel Virtual Machine Restart, or another stop, suspend or revert of it, withdraws the start, and the action fails. Confirm Before Restarting asks before a method that loses anything in the guest that isn’t saved to disk, and before starting it again beside an active virtual machine with the same machine ID, where Kernova’s Settings allow starting one anyway.",
        categoryName: "Virtual Machines")

    @Parameter(title: "Virtual Machine")
    var vm: VMEntity

    @Parameter(title: "Restart Method", default: .graceful)
    var method: VMStopMethod

    @Parameter(title: "Give Up After", defaultUnit: .seconds, supportsNegativeNumbers: false)
    var giveUpAfter: Measurement<UnitDuration>?

    @Parameter(title: "Confirm Before Restarting", default: true)
    var confirmsFirst: Bool

    @Dependency private var gateway: VMIntentGateway

    static var parameterSummary: some ParameterSummary {
        Summary("Restart \(\.$vm)") {
            \.$method
            \.$giveUpAfter
            \.$confirmsFirst
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await runWithConsent { consent in
            try await gateway.restart(
                vm.id, disposition: method.disposition, consent: consent,
                givingUpAfter: giveUpAfter?.converted(to: .seconds).value)
        }
        return .result()
    }
}

struct CancelRestartIntent: ConsentingIntent {
    static let title: LocalizedStringResource = "Cancel Virtual Machine Restart"
    static let description: IntentDescription? = IntentDescription(
        "Withdraws the start a restart owes a virtual machine once its guest shuts down, and a Restart Virtual Machine waiting on it fails. The guest is sent nothing: the shutdown request it already has still stands, so it may still shut down, and the virtual machine stays where that leaves it. Fails for a virtual machine with no restart pending, and for one whose restart Kernova is still sending the shutdown request for or terminating. Confirm Before Cancelling asks first for an Ephemeral virtual machine, which its guest then shutting down returns to its baseline.",
        categoryName: "Virtual Machines")

    @Parameter(title: "Virtual Machine")
    var vm: VMEntity

    @Parameter(title: "Confirm Before Cancelling", default: true)
    var confirmsFirst: Bool

    @Dependency private var gateway: VMIntentGateway

    static var parameterSummary: some ParameterSummary {
        Summary("Cancel the restart of \(\.$vm)") {
            \.$confirmsFirst
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await runWithConsent { consent in
            try await gateway.cancelRestart(vm.id, consent: consent)
        }
        return .result()
    }
}

struct ReconnectVMNetworkIntent: AppIntent {
    static let title: LocalizedStringResource = "Reconnect Virtual Machine Network"
    static let description: IntentDescription? = IntentDescription(
        "Tries the network a running virtual machine is set to use at once, with a fresh series of attempts, and finishes without waiting for it to connect. The virtual machine’s Network Attachment says whether it is connected. One already connected to that network stays as it is. Fails for a virtual machine that is not running, a paused one included, and for one whose network mode is None.",
        categoryName: "Virtual Machines")

    @Parameter(title: "Virtual Machine")
    var vm: VMEntity

    @Dependency private var gateway: VMIntentGateway

    static var parameterSummary: some ParameterSummary {
        Summary("Reconnect the network of \(\.$vm)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await gateway.reconnectNetwork(vm.id)
        return .result()
    }
}

struct WaitForVMIntent: AppIntent {
    static let title: LocalizedStringResource = "Wait for Virtual Machine"
    // "five minutes" is `CommandTimeout.waitDefault`: a description is a
    // literal the metadata processor reads.
    static let description: IntentDescription? = IntentDescription(
        "Waits until a virtual machine is running, is stopped, or has its guest agent connected and up to date, or until Kernova has seen its guest use an IP address, and returns the virtual machine as it is then. Fails once Give Up After passes first, or five minutes without it, and when the virtual machine fails while it waits — though not when a session stops with an error while a restart waits on it, which Kernova starts again at once — or leaves the library. Is Running is met once its guest is executing with no operation holding the virtual machine. Is Stopped is met once the virtual machine is at rest, stopped, with no operation holding it: not while an operation still holds one that reads Stopped, nor by a restart, whose step that powers the guest off starts it again — Restart Virtual Machine finishes once Kernova has started it again. One at rest anywhere else (suspended or not yet booted), or that another copy of Kernova is using, is not stopped, and the wait runs until it gives up. An IP address is returned once the Mac has seen the guest use it since the virtual machine started, which can be before the guest answers on it; waiting for the guest agent waits for a guest that has booted. While another virtual machine keeps the network up, one restarted, or stopped and started, can return the address its guest used before it went down, before it is back. Waiting for an IP address fails at once for a virtual machine that is not running (stopped, suspended or not yet booted), that another copy of Kernova is using, or that Kernova can see no address for, as for one that is bridged; one under way also fails when its virtual machine comes to rest. One an operation holds, such as starting, restoring or setting up, is waited for.",
        categoryName: "Virtual Machines",
        resultValueName: "Virtual Machine")

    @Parameter(title: "Virtual Machine")
    var vm: VMEntity

    @Parameter(title: "Condition", default: .running)
    var condition: VMWaitCondition

    @Parameter(title: "Give Up After", defaultUnit: .seconds, supportsNegativeNumbers: false)
    var giveUpAfter: Measurement<UnitDuration>?

    @Dependency private var gateway: VMIntentGateway

    static var parameterSummary: some ParameterSummary {
        Summary("Wait until \(\.$vm) \(\.$condition)") {
            \.$giveUpAfter
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<VMEntity> {
        .result(
            value: try await gateway.wait(
                vm.id, until: condition.condition,
                givingUpAfter: giveUpAfter?.converted(to: .seconds).value ?? CommandTimeout.waitDefault))
    }
}

/// Brings a VM in front of the user: its display when it has one, else its
/// place in the library.
///
/// The one intent that foregrounds Kernova, because putting the VM in front of
/// the user is the whole of what it does — and the `OpenIntent` Spotlight runs
/// when somebody presses Return on an indexed VM, which is why it reveals
/// rather than refusing every VM that is not running.
struct OpenVMIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Virtual Machine"
    static let description: IntentDescription? = IntentDescription(
        "Shows a virtual machine — its display when it has one, else its place in the library.",
        categoryName: "Virtual Machines")

    static let supportedModes: IntentModes = .foreground(.immediate)

    @Parameter(title: "Virtual Machine")
    var target: VMEntity

    @Dependency private var gateway: VMIntentGateway

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$target)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await gateway.reveal(target.id)
        return .result()
    }
}
