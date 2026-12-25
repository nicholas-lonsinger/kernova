import Foundation
import KernovaCommandModel
import KernovaTestSupport
import KernovaTransferProgress
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

/// The one group-action executor every door shares: which VMs each action
/// acts on, read from capabilities, and what it reports for the rest.
@Suite("VMCommandCore group actions", .serialized, .caseScoped)
@MainActor
struct VMCommandCoreGroupActionTests {
    private let preferences = makeTestPreferences()

    private typealias Harness = WiredCommandCore

    private func makeHarness(
        virtualization: FakeVMEngine = FakeVMEngine(),
        networks: VMNetworkDirectory = VMNetworkDirectory(fileURL: nil),
        organization: VMOrganizationDirectory = VMOrganizationDirectory(fileURL: nil),
        clock: any EngineClock = makePlatformEngineClock()
    ) -> Harness {
        WiredCommandCore(
            virtualization: virtualization, networks: networks, organization: organization,
            preferences: preferences, clock: clock)
    }

    @discardableResult
    private func makeInstance(
        in harness: Harness, name: String, guestOS: VMGuestOS = .linux, lifecycle: VMLifecycle = .stopped,
        mutate: (inout VMConfiguration) -> Void = { _ in }
    ) -> VMInstance {
        RegisteredVMInstanceFixture.register(
            name: name, lifecycle: lifecycle, guestOS: guestOS, library: harness.library, preferences: preferences,
            mutate: mutate)
    }

    /// One VM in each state a group action reads differently, in a folder
    /// holding them all in this order.
    private struct Library {
        let folder: VMGroupReference
        let stopped: VMInstance
        let running: VMInstance
        let paused: VMInstance
        let suspended: VMInstance
        let owesSetup: VMInstance
    }

    private func makeLibrary(in harness: Harness) throws -> Library {
        let stopped = makeInstance(in: harness, name: "Stopped")
        let running = makeInstance(in: harness, name: "Running", lifecycle: .running(sessionID: UUID()))
        let paused = makeInstance(in: harness, name: "Paused", lifecycle: .livePaused(sessionID: UUID()))
        let suspended = makeInstance(in: harness, name: "Suspended", lifecycle: .suspended)
        try VMInstanceFixture.writeSaveFile(for: suspended)
        let owesSetup = makeInstance(in: harness, name: "Fresh", guestOS: .macOS, lifecycle: .initialBoot) {
            $0.installContext = MacOSInstallContext(source: .localFile, localIPSWPath: "/tmp/foo.ipsw")
        }
        let folder = try harness.library.organization.createFolder(
            named: "Lab", members: [stopped, running, paused, suspended, owesSetup].map(\.id))
        return Library(
            folder: VMGroupReference(.folder, named: folder.id.uuidString), stopped: stopped, running: running,
            paused: paused, suspended: suspended, owesSetup: owesSetup)
    }

    private func outcomes(_ report: VMGroupActionReport) -> [String: VMGroupActionOutcome] {
        Dictionary(uniqueKeysWithValues: report.results.map { ($0.vm.name, $0.outcome) })
    }

    // MARK: - Which VMs each action acts on

    @Test("Suspend All saves running and paused guests; Stop All asks only the running one to shut down")
    func suspendAndStopAll() async throws {
        let harness = makeHarness()
        let library = try makeLibrary(in: harness)

        let stopped = try await harness.core.groupAction(.stop, on: library.folder, timeout: nil, catchingUp: true)
        #expect(outcomes(stopped)["Running"] == .asked(verb: .stop))
        #expect(stopped.results.filter { $0.outcome == .asked(verb: .stop) }.count == 1)
        #expect(harness.virtualization.stopCallCount == 1)
        #expect(harness.virtualization.forceStopCallCount == 0)
        #expect(library.suspended.hasSaveFile)
        #expect(library.paused.status == .paused)

        let harness2 = makeHarness()
        let library2 = try makeLibrary(in: harness2)
        let suspended = try await harness2.core.groupAction(
            .suspend, on: library2.folder, timeout: nil, catchingUp: true)
        #expect(
            outcomes(suspended) == [
                "Stopped": .passedOver(reason: .state(standing: "stopped")), "Running": .done(verb: .suspend),
                "Paused": .done(verb: .suspend), "Suspended": .passedOver(reason: .state(standing: "suspended")),
                "Fresh": .passedOver(reason: .state(standing: "not yet booted")),
            ])
        #expect(harness2.virtualization.saveCallCount == 2)
    }

    @Test("Stop All with a deadline reports each guest off, or one still up as one VM's stop refuses it")
    func stopAllWithADeadline() async throws {
        // A guest that ignores the request meets a clock past every deadline
        // the moment its wait arms; one that honors it meets a deadline that
        // never expires, so only its power-off can end the wait.
        for ignoresShutdown in [false, true] {
            let virtualization = FakeVMEngine()
            virtualization.guestIgnoresShutdownRequest = ignoresShutdown
            let clock: any EngineClock = ignoresShutdown ? TestEngineClock() : GatedEngineClock()
            let harness = makeHarness(virtualization: virtualization, clock: clock)
            let running = makeInstance(in: harness, name: "Running", lifecycle: .running(sessionID: UUID()))
            let folder = try harness.library.organization.createFolder(named: "Lab", members: [running.id])

            let report = try await harness.core.groupAction(
                .stop, on: VMGroupReference(.folder, named: folder.id.uuidString), timeout: 30, catchingUp: true)

            let outcome = try #require(report.results.first?.outcome)
            if ignoresShutdown {
                guard case .failed(.timedOut(_, .stop, 30, _)) = outcome else {
                    Issue.record("Expected the stop's own timeout, got \(outcome)")
                    continue
                }
                #expect(report.undone.count == 1)
                #expect(running.status == .running)
            } else {
                #expect(outcome == .done(verb: .stop))
                #expect(running.status == .stopped)
            }
        }
    }

    @Test("Restart All reports a member whose restart Cancel Restart withdrew as withdrawn, leaving nothing undone")
    func restartAllWithAWithdrawnMember() async throws {
        let virtualization = FakeVMEngine()
        virtualization.guestIgnoresShutdownRequest = true
        let harness = makeHarness(virtualization: virtualization)
        let running = makeInstance(in: harness, name: "Running", lifecycle: .running(sessionID: UUID()))
        let folder = try harness.library.organization.createFolder(named: "Lab", members: [running.id])
        let restartAll = Task {
            try await harness.core.groupAction(
                .restart, on: VMGroupReference(.folder, named: folder.id.uuidString), timeout: nil,
                catchingUp: true)
        }
        try await virtualization.stopRequested.wait { virtualization.stopCallCount == 1 }
        try await waitForChange { !(running.lifecycle.session?.stopRequestInFlight ?? false) }

        try harness.core.cancelRestart(.id(running.id), consent: .none)
        let report = try await restartAll.value

        // Left undone, it exits 10 and errors in AppleScript and Shortcuts,
        // though only someone's own Cancel Restart stopped it.
        let outcome = try #require(report.results.first?.outcome)
        guard case .withdrawn(.restart, _) = outcome else {
            Issue.record("Expected the member withdrawn, got \(outcome)")
            return
        }
        #expect(report.undone.isEmpty)
    }

    // MARK: - What it reports

    @Test("A VM whose start asks to confirm a shared machine ID is skipped and listed; the rest start")
    func consentNeedingVMIsSkipped() async throws {
        let harness = makeHarness()
        preferences.allowsDuplicateMachineIDOverride = true
        let identity = Data([7, 7, 7])
        makeInstance(in: harness, name: "Live", lifecycle: .running(sessionID: UUID())) {
            $0.genericMachineIdentifierData = identity
        }
        let twin = makeInstance(in: harness, name: "Twin") { $0.genericMachineIdentifierData = identity }
        let other = makeInstance(in: harness, name: "Other")
        try harness.library.organization.createFolder(named: "Pair", members: [twin.id, other.id])

        // Counted: the question is the start's, asked only when it commits.
        #expect(try harness.core.concernedCounts(in: VMGroupReference(.folder, named: "Pair"))[.start] == 2)
        let report = try await harness.core.groupAction(
            .start, on: VMGroupReference(.folder, named: "Pair"), timeout: nil, catchingUp: true)

        guard case .needsAnswer(.start, let question) = report.results[0].outcome,
            case .confirmationRequired(let prompt) = question
        else {
            Issue.record("expected the twin skipped for a confirmation, got \(report.results[0].outcome)")
            return
        }
        #expect(prompt.kind == .startBesideSharedMachineIdentity)
        #expect(report.results[1].outcome == .done(verb: .start))
        #expect(twin.status == .stopped)
        #expect(other.status == .running)
        #expect(report.undone.map(\.vm.name) == ["Twin"])
    }

    // MARK: - Error mapping

    @Test("A question is a VM to answer for; the quit and another copy's hold are nobody's failure; the rest fail")
    func refusalsMapToOutcomes() {
        let vm = VMSummary(name: "VM", status: .stopped)
        let confirmation = CommandError.confirmationRequired(
            ConfirmationPrompt(
                kind: .startBesideSharedMachineIdentity, title: "T", message: "M", confirmTitle: "C",
                dismissTitle: "D"))
        let account = CommandError.guestAccountPasswordRequired(
            GuestAccountPrompt(vm: vm, username: "me", fullName: "Me", message: "M"))
        for question in [confirmation, account] {
            #expect(
                VMCommandCore.outcome(of: question, takenBy: .resume)
                    == .needsAnswer(verb: .resume, question: question.dto))
        }
        #expect(
            VMCommandCore.outcome(of: .terminating, takenBy: .start)
                == .passedOver(reason: .refused(error: .terminating)))
        // A step refusal names a step of its own, which a group action takes
        // for nobody.
        let step = CommandError.stepRequired(
            StepRequirement(
                message: "M",
                routes: [
                    StepRoute(title: "Own", steps: [.setConfiguration(vm: vm, assignments: [])], ending: .refusedVerb)
                ]))
        #expect(VMCommandCore.outcome(of: step, takenBy: .resume) == .failed(error: step.dto))
        let failed = CommandError.operationFailed(verb: .start, message: "No.")
        #expect(VMCommandCore.outcome(of: failed, takenBy: .start) == .failed(error: failed.dto))
        #expect(
            VMCommandCore.outcome(of: .busy(vm: vm, operation: "saving"), takenBy: .suspend)
                == .failed(error: .busy(vm: vm, operation: "saving")))
        #expect(
            VMCommandCore.outcome(of: .heldByAnotherCopy(vm: vm), takenBy: .start)
                == .passedOver(reason: .state(standing: "in use by another copy of Kernova")))
    }
}
