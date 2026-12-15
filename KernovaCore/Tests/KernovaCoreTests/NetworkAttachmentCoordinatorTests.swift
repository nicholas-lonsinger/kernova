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
        var last: NetworkAttachmentState?
    }

    private struct Harness {
        let coordinator: NetworkAttachmentCoordinator
        let device: MockNetworkDeviceControl
        let provider: MockBridgedInterfaceProvider
        let links: MockNetworkLinkObserver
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
        materialized: [VmnetNetworkSelection] = [.common(.nat), .common(.hostOnly)],
        retryDelays: [TimeInterval] = [],
        vmnetRematerializeDelays: [TimeInterval] = NetworkAttachmentCoordinator.defaultVmnetRematerializeDelays,
        clock: any EngineClock = TestEngineClock()
    ) -> Harness {
        let provider = MockBridgedInterfaceProvider(available: available, primary: primary)
        let vmnet = ScriptedVmnetNetworks()
        let owner = UUID()
        let sessionNetworks = vmnet.service.sessionNetworks(ownedBy: owner)
        let device = MockNetworkDeviceControl(plan: devicePlan, vmnetNetworks: sessionNetworks)
        // In order: joining a network takes the VM off the one before it.
        for network in materialized { vmnet.join(network, through: sessionNetworks) }
        let choiceBox = ChoiceBox(choice)
        let eligibility = EligibilityBox()
        let reports = ReportBox()
        let links = MockNetworkLinkObserver()
        let coordinator = NetworkAttachmentCoordinator(
            vmName: "Test VM",
            device: device,
            interfaces: provider,
            linkObserver: links,
            vmnetNetworks: sessionNetworks,
            entitlements: entitled ? .entitled : .unentitled,
            retryDelays: retryDelays,
            vmnetRematerializeDelays: vmnetRematerializeDelays,
            clock: clock,
            isEligible: { eligibility.eligible },
            choice: { choiceBox.choice },
            onAttachmentChange: { reports.last = $0 })
        return Harness(
            coordinator: coordinator, device: device, provider: provider, links: links,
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
        #expect(h.coordinator.isPending)
        try await h.vmnet.operations.createEntered.wait { h.materializeRequests == [.hostOnly] }

        // The user switches back before the named network's create returns.
        h.choiceBox.choice = NetworkChoice(
            mode: .hostOnly, bridgedInterfaceIdentifier: nil, membership: .isolated)
        h.coordinator.configurationChanged()
        #expect(h.device.currentPlan == .vmnet(.own(.hostOnly)))
        #expect(!h.coordinator.isPending)

        createHold.signal()
        try await h.coordinator.vmnetMaterializationTaskForTesting?.joined()

        #expect(h.subnet(.hostOnly, .vm(h.owner)) != nil)
        #expect(h.subnet(.hostOnly, .named(lab)) == nil)
        #expect(h.vmnet.operations.releasedNetworks.count == 1)
        #expect(h.device.currentPlan == .vmnet(.own(.hostOnly)))
        #expect(!h.coordinator.isPending)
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
        h.device.plan = nil
        h.coordinator.attachmentWasDisconnected(error: TestFailure("undock"))
        try await h.coordinator.vmnetMaterializationTaskForTesting?.joined()

        #expect(!h.device.appliedPlans.contains(.bridged("en0")))
        #expect(h.device.currentPlan == .vmnet(.own(.nat)))
        #expect(h.subnet(.nat, .vm(h.owner)) != nil)
        #expect(!h.coordinator.isPending)
        h.coordinator.stop()
    }

    // MARK: - Retries

    /// One attach the host accepts and then fails, as macOS 27.2.1 was observed
    /// to: the attach's own interfaces post link changes on both sides of the
    /// disconnect.
    private func failAttach(_ h: Harness) {
        h.links.postChange()
        h.links.postChange()
        h.coordinator.attachmentWasDisconnected(error: TestFailure("Internal Network Error"))
        h.links.postChange()
    }

    @Test("An attach the host keeps failing is retried at 1, 2, 4 and 8 s and then left, whatever links it changes")
    func failingAttachSpendsTheLadder() async throws {
        let clock = GatedEngineClock()
        let h = makeHarness(
            choice: NetworkChoice(mode: .nat, bridgedInterfaceIdentifier: nil),
            entitled: true,
            retryDelays: NetworkAttachmentCoordinator.defaultRetryDelays,
            clock: clock)
        h.coordinator.activate()

        var waits: [TimeInterval] = []
        failAttach(h)
        // Bounded past the ladder, so a ladder that never ends fails the test.
        while let rung = clock.parked.first, waits.count < 10 {
            #expect(clock.parked.count == 1)
            #expect(h.reports.last == .detached(retrying: true))
            waits.append(rung.seconds)
            clock.advance(seconds: rung.seconds)
            clock.release(rung)
            await clock.completion(of: rung)
            failAttach(h)
        }

        #expect(waits == [1, 2, 4, 8])
        #expect(h.device.appliedPlans.count == 5)
        #expect(h.reports.last == .detached(retrying: false))

        h.coordinator.reconnect()
        #expect(h.reports.last == .attached(.vmnet(.common(.nat))))
        failAttach(h)
        #expect(clock.parked.map(\.seconds) == [1])
        h.coordinator.stop()
    }

    @Test("An attachment that held is replaced at once when it drops, however many attaches came before it")
    func heldAttachmentIsReplacedAtOnce() async throws {
        let clock = GatedEngineClock()
        let h = makeHarness(
            choice: NetworkChoice(mode: .nat, bridgedInterfaceIdentifier: nil),
            entitled: true,
            retryDelays: [1],
            clock: clock)
        h.coordinator.activate()
        failAttach(h)
        let rung = try #require(clock.parked.first)
        clock.release(rung)
        await clock.completion(of: rung)
        #expect(h.device.appliedPlans.count == 2)

        clock.advance(seconds: 3600)
        h.coordinator.attachmentWasDisconnected(error: TestFailure("the network went away"))

        #expect(h.reports.last == .attached(.vmnet(.common(.nat))))
        #expect(h.device.appliedPlans.count == 3)
        h.coordinator.stop()
    }

    @Test("A Bridged VM whose attaches are spent bridges again when its interface leaves and returns")
    func returnedInterfaceStartsTheLadderOver() async throws {
        let h = makeHarness(
            choice: NetworkChoice(mode: .bridged, bridgedInterfaceIdentifier: "en1"),
            available: [Self.ethernet],
            entitled: true,
            materialized: [.own(.nat)])
        h.coordinator.activate()
        failAttach(h)
        #expect(h.reports.last == .detached(retrying: false))

        h.provider.setAvailable([])
        h.links.postChange()
        #expect(h.reports.last == .attached(.vmnet(.own(.nat))))

        h.provider.setAvailable([Self.ethernet])
        h.links.postChange()
        #expect(h.reports.last == .attached(.bridged("en1")))
        h.coordinator.stop()
    }

    @Test("Once its network can't be made, a detached VM reads as not retrying, and Reconnect reattaches it")
    func spentAttemptsReadAsNotRetryingAndReconnectReattaches() async throws {
        let clock = GatedEngineClock()
        let h = makeHarness(
            choice: NetworkChoice(mode: .hostOnly, bridgedInterfaceIdentifier: nil, membership: .isolated),
            entitled: true,
            vmnetRematerializeDelays: [1],
            clock: clock)
        h.vmnet.operations.setCreateNetworkError(TestFailure("the network can't be made"))
        h.coordinator.activate()

        try await clock.sleepRequested.wait { !clock.parked.isEmpty }
        #expect(h.reports.last == .detached(retrying: true))

        clock.release(try #require(clock.parked.first))
        try await h.coordinator.vmnetMaterializationTaskForTesting?.joined()
        #expect(clock.parked.isEmpty)
        #expect(h.reports.last == .detached(retrying: false))

        h.vmnet.operations.setCreateNetworkError(nil)
        h.coordinator.reconnect()
        try await h.coordinator.vmnetMaterializationTaskForTesting?.joined()
        #expect(h.reports.last == .attached(.vmnet(.own(.hostOnly))))
        h.coordinator.stop()
    }

    @Test("While an operation holds the session, a retry coming due and a disconnect still report the device")
    func aHeldSessionStillReportsItsDevice() async throws {
        let clock = GatedEngineClock()
        let h = makeHarness(
            choice: NetworkChoice(mode: .hostOnly, bridgedInterfaceIdentifier: nil, membership: .isolated),
            entitled: true,
            materialized: [.own(.hostOnly)],
            retryDelays: [1],
            clock: clock)
        h.coordinator.activate()
        failAttach(h)
        #expect(h.reports.last == .detached(retrying: true))

        // The rung comes due while the session is held, so it is dropped and
        // nothing is scheduled.
        h.eligibility.eligible = false
        let rung = try #require(clock.parked.first)
        clock.release(rung)
        await clock.completion(of: rung)
        #expect(h.reports.last == .detached(retrying: false))

        h.eligibility.eligible = true
        h.coordinator.reconnect()
        #expect(h.reports.last == .attached(.vmnet(.own(.hostOnly))))

        h.eligibility.eligible = false
        h.coordinator.attachmentWasDisconnected(error: TestFailure("the interface failed to start"))
        #expect(h.reports.last == .detached(retrying: false))
        h.coordinator.stop()
    }
}
