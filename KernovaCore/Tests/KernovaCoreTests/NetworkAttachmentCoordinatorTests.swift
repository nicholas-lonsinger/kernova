import Foundation
import KernovaCommandModel
import KernovaTestSupport
import KernovaTransferProgress
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

@Suite("NetworkAttachmentCoordinator Tests", .caseScoped)
@MainActor
struct NetworkAttachmentCoordinatorTests {
    private static let wiFi = BridgedInterface(identifier: "en0", localizedDisplayName: "Wi-Fi")
    private static let ethernet = BridgedInterface(
        identifier: "en1", localizedDisplayName: "Ethernet")

    /// Mutable choice the coordinator's `choice` closure reads, standing in for
    /// the live `VMConfiguration`.
    @MainActor
    private final class ChoiceBox {
        var choice: NetworkChoice?
        init(_ choice: NetworkChoice?) { self.choice = choice }
    }

    /// Whether the coordinator's `isEligible` closure answers yes, standing in
    /// for whether an operation holds the session.
    @MainActor
    private final class EligibilityBox {
        var eligible = true
    }

    /// What the coordinator reported last — what the VM's surfaces read.
    @MainActor
    private final class ReportBox {
        var last: NetworkAttachmentState? {
            didSet { changed.notify() }
        }
        /// The clock's gate, so one wait sees a report and an armed timer.
        private let changed: AsyncGate

        init(changed: AsyncGate) { self.changed = changed }

        func wait(for state: NetworkAttachmentState) async throws {
            try await changed.wait { self.last == state }
        }
    }

    private struct Harness {
        let coordinator: NetworkAttachmentCoordinator
        let device: MockNetworkDeviceControl
        let links: MockNetworkLinkObserver
        let clock: GatedEngineClock
        let provider: MockBridgedInterfaceProvider
        let vmnet: ScriptedVmnetNetworks
        /// The VM the coordinator's session view is for.
        let owner: UUID
        let choiceBox: ChoiceBox
        let eligibility: EligibilityBox
        let reports: ReportBox
        /// How many networks the harness stood up before the coordinator ran.
        let preMaterialized: Int

        /// The kind of every network created since the harness stood its own
        /// up, failed creates included, in call order.
        var materializeRequests: [VmnetNetworkKind] {
            Array(vmnet.operations.createdKinds.dropFirst(preMaterialized))
        }

        /// The subnet the `kind` network in `scope` hands out, `nil` while it
        /// is not materialized.
        func subnet(_ kind: VmnetNetworkKind, _ scope: VmnetNetworkID.Scope) -> IPv4Subnet? {
            vmnet.service.ipv4Subnet(for: VmnetNetworkID(kind: kind, scope: scope))
        }
    }

    private func makeHarness(
        choice: NetworkChoice?,
        devicePlan: NetworkAttachmentPlan? = nil,
        available: [BridgedInterface] = [],
        primary: String? = nil,
        entitled: Bool = false,
        materialized: [VmnetNetworkSelection] = [.common(.nat), .common(.hostOnly)]
    ) -> Harness {
        let clock = GatedEngineClock()
        let links = MockNetworkLinkObserver()
        let provider = MockBridgedInterfaceProvider(available: available, primary: primary)
        let vmnet = ScriptedVmnetNetworks()
        let owner = UUID()
        let sessionNetworks = vmnet.service.sessionNetworks(ownedBy: owner)
        let device = MockNetworkDeviceControl(plan: devicePlan, vmnetNetworks: sessionNetworks)
        // In order: joining a network takes the VM off the one before it.
        for network in materialized { vmnet.join(network, through: sessionNetworks) }
        let choiceBox = ChoiceBox(choice)
        let eligibility = EligibilityBox()
        let reports = ReportBox(changed: clock.sleepRequested)
        let coordinator = NetworkAttachmentCoordinator(
            vmName: "Test VM",
            device: device,
            interfaces: provider,
            linkObserver: links,
            vmnetNetworks: sessionNetworks,
            entitlements: entitled ? .entitled : .unentitled,
            clock: clock,
            isEligible: { eligibility.eligible },
            choice: { choiceBox.choice },
            onAttachmentChange: { reports.last = $0 })
        return Harness(
            coordinator: coordinator, device: device, links: links, clock: clock, provider: provider,
            vmnet: vmnet, owner: owner, choiceBox: choiceBox, eligibility: eligibility, reports: reports,
            preMaterialized: vmnet.operations.createdKinds.count)
    }

    // MARK: - Session start

    @Test("A materialization a later switch overtook leaves the VM on the network its device is on")
    func overtakenMaterializationLeavesTheDevicesNetwork() async throws {
        let lab = UUID()
        let h = makeHarness(
            choice: NetworkChoice(mode: .hostOnly, bridgedInterfaceIdentifier: nil, membership: .isolated),
            devicePlan: .vmnet(.own(.hostOnly)),
            entitled: true,
            materialized: [.own(.hostOnly)])
        h.coordinator.activate()
        #expect(h.device.appliedPlans.isEmpty)

        let createHold = DispatchSemaphore(value: 0)
        h.vmnet.operations.setCreateHold(createHold)
        h.choiceBox.choice = NetworkChoice(
            mode: .hostOnly, bridgedInterfaceIdentifier: nil, membership: .network(lab))
        h.coordinator.configurationChanged()
        #expect(h.reports.last == .detached(retrying: true))
        try await h.vmnet.operations.createEntered.wait { h.materializeRequests == [.hostOnly] }

        // The user switches back before the named network's create returns.
        h.choiceBox.choice = NetworkChoice(
            mode: .hostOnly, bridgedInterfaceIdentifier: nil, membership: .isolated)
        h.coordinator.configurationChanged()
        #expect(h.reports.last == .attached(.vmnet(.own(.hostOnly))))

        createHold.signal()
        try await h.vmnet.operations.networkReleased.wait { h.vmnet.operations.releasedNetworks.count == 1 }

        #expect(h.subnet(.hostOnly, .vm(h.owner)) != nil)
        #expect(h.subnet(.hostOnly, .named(lab)) == nil)
        #expect(h.device.currentPlan == .vmnet(.own(.hostOnly)))
        #expect(h.reports.last == .attached(.vmnet(.own(.hostOnly))))
        h.coordinator.stop()
    }

    // MARK: - Disconnect

    @Test("A Bridged VM whose interface is gone joins its own NAT network, never the default-route interface")
    func goneInterfaceJoinsOwnNATNotPrimary() async throws {
        let h = makeHarness(
            choice: NetworkChoice(mode: .bridged, bridgedInterfaceIdentifier: "en1"),
            devicePlan: .bridged("en1"),
            available: [Self.ethernet],
            primary: "en1",
            entitled: true)
        h.coordinator.activate()

        // en1 undocked: the host now offers only Wi-Fi, which carries the
        // default route.
        h.provider.setAvailable([Self.wiFi])
        h.provider.setPrimary("en0")
        h.coordinator.attachmentWasDisconnected(error: TestFailure("undock"))
        h.clock.release(try #require(h.clock.parked.first))
        try await h.reports.wait(for: .attached(.vmnet(.own(.nat))))

        #expect(!h.device.appliedPlans.contains(.bridged("en0")))
        #expect(h.device.currentPlan == .vmnet(.own(.nat)))
        #expect(h.subnet(.nat, .vm(h.owner)) != nil)
        h.coordinator.stop()
    }

    // MARK: - Eligibility

    @Test("While an operation holds the session, a retry coming due and a disconnect still report the device")
    func aHeldSessionStillReportsItsDevice() async throws {
        let h = makeHarness(
            choice: NetworkChoice(mode: .hostOnly, bridgedInterfaceIdentifier: nil, membership: .isolated),
            entitled: true)
        h.vmnet.operations.setCreateNetworkError(TestFailure("the network can't be made"))
        h.coordinator.activate()
        try await h.clock.sleepRequested.wait { !h.clock.parked.isEmpty }
        #expect(h.reports.last == .detached(retrying: true))

        // The retry comes due while the session is held, so it is dropped and
        // nothing is scheduled.
        h.eligibility.eligible = false
        let rung = try #require(h.clock.parked.first)
        h.clock.release(rung)
        await h.clock.completion(of: rung)
        #expect(h.reports.last == .detached(retrying: false))

        h.eligibility.eligible = true
        h.vmnet.operations.setCreateNetworkError(nil)
        h.coordinator.reconnect()
        try await h.reports.wait(for: .attached(.vmnet(.own(.hostOnly))))

        h.eligibility.eligible = false
        h.coordinator.attachmentWasDisconnected(error: TestFailure("the interface failed to start"))
        #expect(h.reports.last == .detached(retrying: false))
        h.coordinator.stop()
    }

    // MARK: - Simulation

    /// What the host does with one attempt, and when it says so.
    private enum Attempt: CaseIterable {
        /// The host provides neither the plan nor the network it needs.
        case refused
        /// The attach is accepted and fails later, before or after a second,
        /// with or without the link change the attach itself posts.
        case failsSoon, failsSoonAfterLinkChange, failsLate, failsLateAfterLinkChange

        var accepted: Bool { self != .refused }
        var postsLinkChange: Bool { self == .failsSoonAfterLinkChange || self == .failsLateAfterLinkChange }
        var secondsToFail: TimeInterval { self == .failsLate || self == .failsLateAfterLinkChange ? 1.1 : 0.15 }
    }

    /// One attempt, and whether link changes and repeated reports of its
    /// failure arrive while the device is detached for it.
    private struct Round: CustomStringConvertible {
        let attempt: Attempt
        let eventsWhileDetached: Bool

        static let all = Attempt.allCases.flatMap { attempt in
            [false, true].map { Round(attempt: attempt, eventsWhileDetached: $0) }
        }

        var description: String { "\(attempt)\(eventsWhileDetached ? "+events" : "")" }
    }

    /// A Bridged goal, whose plan is refused outright, and a vmnet one, whose
    /// network has to be materialized first.
    private enum Goal: CaseIterable {
        case bridged, ownNAT
    }

    /// What is to earn a spent goal fresh attempts.
    private enum Cause: CaseIterable {
        case reconnect, configurationChange, activation, differingPlan
    }

    private func makeSimulation(_ goal: Goal) -> Harness {
        let choice =
            switch goal {
            case .bridged: NetworkChoice(mode: .bridged, bridgedInterfaceIdentifier: "en0")
            case .ownNAT: NetworkChoice(mode: .nat, bridgedInterfaceIdentifier: nil, membership: .isolated)
            }
        return makeHarness(choice: choice, available: [Self.wiFi], primary: "en0", entitled: true, materialized: [])
    }

    private func setHost(_ h: Harness, accepts: Bool) {
        h.device.refusesPlans = !accepts
        h.vmnet.operations.setCreateNetworkError(accepts ? nil : TestFailure("the host provides no network"))
    }

    private func disconnect(_ h: Harness) {
        h.coordinator.attachmentWasDisconnected(error: TestFailure("the interface failed to start"))
    }

    /// Waits until the attempt under way has attached, left a timer, or been
    /// the last.
    private func settle(_ h: Harness) async throws {
        try await h.clock.sleepRequested.wait {
            h.device.currentPlan != nil || !h.clock.parked.isEmpty || h.reports.last == .detached(retrying: false)
        }
    }

    /// Lets the pending retry's delay pass, answering how long it was; `nil`
    /// when none is pending.
    private func passDelay(_ h: Harness) async -> TimeInterval? {
        guard let rung = h.clock.parked.first else { return nil }
        h.clock.advance(seconds: rung.seconds)
        h.clock.release(rung)
        await h.clock.completion(of: rung)
        return rung.seconds
    }

    /// Fails every attempt that follows `start` the ways `script` repeats,
    /// until recovery stops or has gone on for `limit` attempts, answering the
    /// delays it waited out.
    @discardableResult
    private func fail(
        _ h: Harness, _ script: [Round], limit: Int = 20, from start: () -> Void
    ) async throws -> [TimeInterval] {
        var delays: [TimeInterval] = []
        for index in 0..<limit {
            let round = script[index % script.count]
            setHost(h, accepts: round.attempt.accepted)
            if index == 0 {
                start()
            } else if h.device.currentPlan == nil {
                guard let delay = await passDelay(h) else { break }
                delays.append(delay)
            }
            if round.eventsWhileDetached, h.device.currentPlan == nil {
                h.links.deliverChange()
                disconnect(h)
            }
            try await settle(h)
            if h.device.currentPlan != nil {
                if round.attempt.postsLinkChange { h.links.deliverChange() }
                h.clock.advance(seconds: round.attempt.secondsToFail)
                disconnect(h)
            }
            if round.eventsWhileDetached {
                h.links.deliverChange()
                disconnect(h)
            }
        }
        return delays
    }

    @Test(
        "A host that keeps failing gets at most 7 attaches, whatever order its events come in", arguments: Goal.allCases
    )
    private func aFailingHostGetsBoundedAttaches(goal: Goal) async throws {
        for first in Round.all {
            for second in Round.all {
                for third in Round.all {
                    let script = [first, second, third]
                    let h = makeSimulation(goal)
                    let delays = try await fail(h, script) { h.coordinator.activate() }
                    #expect(h.device.appliedPlans.count <= 7, "\(script)")
                    #expect(delays == [1, 2, 4, 8, 16, 32], "\(script)")
                    #expect(h.clock.parked.isEmpty, "\(script)")
                    #expect(h.reports.last == .detached(retrying: false), "\(script)")
                    h.coordinator.stop()
                }
            }
        }
    }

    @Test("A host that recovers while attempts remain ends attached", arguments: Goal.allCases)
    private func aRecoveredHostEndsAttached(goal: Goal) async throws {
        for round in Round.all {
            for failures in 0...6 {
                let h = makeSimulation(goal)
                try await fail(h, [round], limit: failures) { h.coordinator.activate() }
                setHost(h, accepts: true)
                if failures == 0 {
                    h.coordinator.activate()
                } else {
                    _ = await passDelay(h)
                }
                try await settle(h)
                h.links.deliverChange()
                #expect(h.device.currentPlan != nil, "\(round) × \(failures)")
                #expect(h.clock.parked.isEmpty, "\(round) × \(failures)")
                h.coordinator.stop()
            }
        }
    }

    @Test("A spent goal attaches again only for a cause Kernova's own attach can't produce", arguments: Goal.allCases)
    private func aSpentGoalNeedsACause(goal: Goal) async throws {
        // Nothing the host does resolves an app-managed network's choice to
        // another plan.
        for cause in Cause.allCases where goal == .bridged || cause != .differingPlan {
            for round in Round.all {
                let h = makeSimulation(goal)
                try await fail(h, [round]) { h.coordinator.activate() }
                let spent = h.device.appliedPlans.count

                setHost(h, accepts: true)
                h.clock.advance(seconds: 3600)
                h.links.deliverChange()
                disconnect(h)
                #expect(h.device.appliedPlans.count == spent, "\(cause), \(round)")
                #expect(h.reports.last == .detached(retrying: false), "\(cause), \(round)")

                let delays = try await fail(h, [round]) {
                    switch cause {
                    case .reconnect:
                        h.coordinator.reconnect()
                    case .configurationChange:
                        // Automatic resolves to the same interface.
                        h.choiceBox.choice =
                            goal == .bridged
                            ? NetworkChoice(mode: .bridged, bridgedInterfaceIdentifier: nil)
                            : NetworkChoice(mode: .hostOnly, bridgedInterfaceIdentifier: nil, membership: .isolated)
                        h.coordinator.configurationChanged()
                    case .activation:
                        h.coordinator.activate()
                    case .differingPlan:
                        h.provider.setAvailable([])
                        h.links.deliverChange()
                    }
                }
                #expect(delays.count == 6, "\(cause), \(round)")
                #expect(
                    h.device.appliedPlans.count - spent == (round.attempt.accepted ? 7 : 0), "\(cause), \(round)")
                h.coordinator.stop()
            }
        }
    }
}
