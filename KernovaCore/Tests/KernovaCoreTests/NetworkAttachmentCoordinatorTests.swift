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
        clock: any EngineClock = GatedEngineClock()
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
        #expect(h.reports.last == .detached)
        let overtaken = try #require(h.coordinator.nextStepForTesting)
        try await h.vmnet.operations.createEntered.wait { h.materializeRequests == [.hostOnly] }

        // The user switches back before the named network's create returns.
        h.choiceBox.choice = NetworkChoice(
            mode: .hostOnly, bridgedInterfaceIdentifier: nil, membership: .isolated)
        h.coordinator.configurationChanged()
        #expect(h.device.currentPlan == .vmnet(.own(.hostOnly)))

        createHold.signal()
        try await overtaken.joined()

        #expect(h.subnet(.hostOnly, .vm(h.owner)) != nil)
        #expect(h.subnet(.hostOnly, .named(lab)) == nil)
        #expect(h.vmnet.operations.releasedNetworks.count == 1)
        #expect(h.device.currentPlan == .vmnet(.own(.hostOnly)))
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
        try await h.coordinator.nextStepForTesting?.joined()

        #expect(!h.device.appliedPlans.contains(.bridged("en0")))
        #expect(h.device.currentPlan == .vmnet(.own(.nat)))
        #expect(h.subnet(.nat, .vm(h.owner)) != nil)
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

    /// Ends the wait recovery is in, and with it makes the next attempt.
    private func endWait(_ clock: GatedEngineClock) async throws -> TimeInterval {
        let wait = try #require(clock.parked.first)
        #expect(clock.parked.count == 1)
        clock.advance(seconds: wait.seconds)
        clock.release(wait)
        await clock.completion(of: wait)
        return wait.seconds
    }

    @Test("An attach the host keeps failing is retried twice as far apart each time, up to hourly, whatever links it changes")
    func failingAttachIsRetriedFurtherApart() async throws {
        let clock = GatedEngineClock()
        let h = makeHarness(
            choice: NetworkChoice(mode: .nat, bridgedInterfaceIdentifier: nil), entitled: true, clock: clock)
        h.coordinator.activate()

        var waits: [TimeInterval] = []
        for _ in 0..<14 {
            failAttach(h)
            #expect(h.reports.last == .detached)
            waits.append(try await endWait(clock))
        }

        #expect(waits == [1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024, 2048, 3600, 3600])
        #expect(h.device.appliedPlans.count == 15)

        failAttach(h)
        h.coordinator.reconnect()
        #expect(h.reports.last == .attached(.vmnet(.common(.nat))))
        failAttach(h)
        #expect(clock.parked.map(\.seconds) == [1])
        h.coordinator.stop()
    }

    @Test("An attachment that held is replaced at once when it drops, and the waits before it are forgotten")
    func heldAttachmentIsReplacedAtOnce() async throws {
        let clock = GatedEngineClock()
        let h = makeHarness(
            choice: NetworkChoice(mode: .nat, bridgedInterfaceIdentifier: nil), entitled: true, clock: clock)
        h.coordinator.activate()
        for _ in 0..<3 {
            failAttach(h)
            _ = try await endWait(clock)
        }

        clock.advance(seconds: 7200)
        h.coordinator.attachmentWasDisconnected(error: TestFailure("the network went away"))
        #expect(h.reports.last == .attached(.vmnet(.common(.nat))))
        #expect(clock.parked.isEmpty)

        failAttach(h)
        #expect(clock.parked.map(\.seconds) == [1])
        h.coordinator.stop()
    }

    @Test("A Bridged VM waiting to attach again does so at once when its interface leaves and returns")
    func returnedInterfaceEndsTheWait() async throws {
        let h = makeHarness(
            choice: NetworkChoice(mode: .bridged, bridgedInterfaceIdentifier: "en1"),
            available: [Self.ethernet],
            entitled: true,
            materialized: [.own(.nat)])
        h.coordinator.activate()
        failAttach(h)
        #expect(h.reports.last == .detached)

        h.provider.setAvailable([])
        h.links.postChange()
        #expect(h.reports.last == .attached(.vmnet(.own(.nat))))

        h.provider.setAvailable([Self.ethernet])
        h.links.postChange()
        #expect(h.reports.last == .attached(.bridged("en1")))
        h.coordinator.stop()
    }

    @Test("A network that can't be made is tried again until it can be")
    func unmadeNetworkIsTriedUntilMade() async throws {
        let clock = GatedEngineClock()
        let h = makeHarness(
            choice: NetworkChoice(mode: .hostOnly, bridgedInterfaceIdentifier: nil, membership: .isolated),
            entitled: true,
            clock: clock)
        h.vmnet.operations.setCreateNetworkError(TestFailure("the network can't be made"))
        h.coordinator.activate()
        try await h.coordinator.nextStepForTesting?.joined()
        #expect(h.reports.last == .detached)

        #expect(try await endWait(clock) == 1)
        try await h.coordinator.nextStepForTesting?.joined()
        #expect(clock.parked.map(\.seconds) == [2])

        h.vmnet.operations.setCreateNetworkError(nil)
        _ = try await endWait(clock)
        try await h.coordinator.nextStepForTesting?.joined()
        #expect(h.reports.last == .attached(.vmnet(.own(.hostOnly))))
        h.coordinator.stop()
    }

    @Test("A wait that ends while an operation holds the session attaches nothing, and a disconnect then is still reported")
    func aHeldSessionStillReportsItsDevice() async throws {
        let clock = GatedEngineClock()
        let h = makeHarness(
            choice: NetworkChoice(mode: .hostOnly, bridgedInterfaceIdentifier: nil, membership: .isolated),
            entitled: true,
            materialized: [.own(.hostOnly)],
            clock: clock)
        h.coordinator.activate()
        failAttach(h)
        let attaches = h.device.appliedPlans.count

        h.eligibility.eligible = false
        _ = try await endWait(clock)
        #expect(h.device.appliedPlans.count == attaches)
        #expect(clock.parked.isEmpty)

        h.eligibility.eligible = true
        h.coordinator.reconnect()
        #expect(h.reports.last == .attached(.vmnet(.own(.hostOnly))))

        h.eligibility.eligible = false
        h.coordinator.attachmentWasDisconnected(error: TestFailure("the interface failed to start"))
        #expect(h.reports.last == .detached)
        h.coordinator.stop()
    }
}
