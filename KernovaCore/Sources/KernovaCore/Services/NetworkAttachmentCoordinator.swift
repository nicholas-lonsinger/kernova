import Foundation
import KernovaCommandModel
import KernovaLogging
import KernovaTransferProgress

/// A realizable network attachment for a live VM, as recovery plans it.
package enum NetworkAttachmentPlan: Equatable, Sendable {
    /// The system NAT attachment — the NAT mode in an unentitled build.
    case nat
    case bridged(String)
    /// An app-managed vmnet network — Host Only, and NAT in an
    /// entitled build.
    case vmnet(VmnetNetworkSelection)

    /// Where a Bridged choice attaches while its interface can't be bridged:
    /// the VM's own NAT network. No other guest joins it, so it adds no
    /// guest-to-guest reach, and no VM sharing this one's MAC address can be
    /// on it (``VMMACAddressRegistry`` compares the configured network, which
    /// for Bridged is not this one).
    package static let bridgedFallback = NetworkAttachmentPlan.vmnet(
        VmnetNetworkSelection(kind: .nat, membership: .isolated))

    /// The app-managed network this plan attaches to, `nil` for plans vmnet
    /// does not back.
    var vmnetSelection: VmnetNetworkSelection? {
        guard case .vmnet(let selection) = self else { return nil }
        return selection
    }
}

/// A live VM's network device as attachment recovery last reported it.
package enum NetworkAttachmentState: Equatable, Sendable {
    case attached(NetworkAttachmentPlan)
    /// No attachment. `retrying` is whether recovery has an attempt under way,
    /// so that it tries again with no further event.
    case detached(retrying: Bool)
}

/// The network the user chose for a VM, as attachment recovery needs it.
package struct NetworkChoice: Equatable {
    package let joinedNetwork: VMJoinedNetwork
    /// The persisted bridged interface, `nil` for Automatic.
    let bridgedInterfaceIdentifier: String?

    /// The plan this choice attaches by on the host as it is now — what a
    /// boot builds (`holding` nil) and what recovery keeps a live device on
    /// (`holding` the device's current plan). `nil` only when this build
    /// cannot attach the choice.
    ///
    /// Bridged attaches over its interface while the host offers it
    /// (``BridgedInterfaceSelection/interface(persisted:held:available:primary:)``)
    /// and otherwise to ``NetworkAttachmentPlan/bridgedFallback`` — never over
    /// another interface, whose network the user did not choose.
    package func plan(
        entitlements: EntitlementService, interfaces: any BridgedInterfaceProviding,
        holding held: NetworkAttachmentPlan?
    ) -> NetworkAttachmentPlan? {
        guard let realization = entitlements.realization(of: joinedNetwork) else { return nil }
        switch realization {
        case .systemNAT:
            return .nat
        case .vmnet(let selection):
            return .vmnet(selection)
        case .bridged:
            let heldInterface: String? = if case .bridged(let identifier)? = held { identifier } else { nil }
            let interface = BridgedInterfaceSelection.interface(
                persisted: bridgedInterfaceIdentifier, held: heldInterface,
                available: interfaces.interfaces().map(\.identifier),
                primary: bridgedInterfaceIdentifier == nil ? interfaces.primaryInterfaceIdentifier() : nil)
            return interface.map(NetworkAttachmentPlan.bridged) ?? .bridgedFallback
        }
    }
}

extension VMConfiguration {
    /// The network the user chose, as attachment recovery consumes it; `nil`
    /// when the VM has no network device.
    package var networkChoice: NetworkChoice? {
        joinedNetwork.map {
            NetworkChoice(joinedNetwork: $0, bridgedInterfaceIdentifier: bridgedInterfaceIdentifier)
        }
    }
}

/// A live VM's network device, as attachment recovery drives it.
@MainActor
package protocol NetworkDeviceControlling: AnyObject {
    /// The plan the device's current attachment realizes, `nil` while detached.
    var currentPlan: NetworkAttachmentPlan? { get }
    /// Realizes `plan` on the device; applying a vmnet plan makes the VM a
    /// member of that network. Returns `false` when the host cannot provide it
    /// right now — the bridge interface vanished since resolution, or the
    /// vmnet network is not materialized.
    func apply(_ plan: NetworkAttachmentPlan) -> Bool
    func detach()
    /// The device's attachment is already gone
    /// (``NetworkAttachmentCoordinator/attachmentWasDisconnected(error:)``);
    /// reflect that.
    func attachmentWasDisconnected()
}

/// Host link-change events, as attachment recovery consumes them.
@MainActor
package protocol NetworkLinkObserving: AnyObject {
    /// Starts delivering link-change events to `onChange` until `stop()`.
    func start(onChange: @escaping @MainActor () -> Void)
    func stop()
}

/// Keeps one VM session's live network attachment realizing the mode the user
/// chose — across VZ's attachment-disconnect callback, a boot or restore that
/// came up detached, host link changes, live mode/interface edits, and the
/// user's Reconnect.
///
/// Recovery only narrows exposure (docs/NETWORKING.md): after each event it
/// acts on, the device is on the plan
/// ``NetworkChoice/plan(entitlements:interfaces:holding:)`` answers, or
/// detached while that plan can't attach. A Bridged VM whose interface is gone
/// is on its own NAT network, never on another interface's network.
///
/// Its attempts at a plan are bounded by the ``NetworkAttachmentGoal`` it
/// pursues.
///
/// Created by the bring-up alongside the `VZVirtualMachine`, and activated on
/// every edge where the session's guest begins to run. Attaching is gated
/// through `isEligible` to a guest that executes with no stop pending —
/// Kernova's choice to keep attachment churn away from a guest a boot, a
/// restore, a pause or a state save holds still; runtime attachment swaps
/// themselves carry no VZ state precondition. An event dropped while it is
/// ineligible is answered by the next activation.
@MainActor
package final class NetworkAttachmentCoordinator {
    private static let logger = KernovaLogger(
        subsystem: "app.kernova", category: "NetworkAttachmentCoordinator")

    private let vmName: String
    private let device: any NetworkDeviceControlling
    private let interfaces: any BridgedInterfaceProviding
    private let linkObserver: any NetworkLinkObserving
    private let vmnetNetworks: VmnetSessionNetworks
    /// What this build authorizes, which decides how each network the user
    /// chooses is attached (``EntitlementService/realization(of:)``).
    private let entitlements: EntitlementService
    private let clock: any EngineClock
    private let isEligible: @MainActor () -> Bool
    private let choice: @MainActor () -> NetworkChoice?
    private let onAttachmentChange: @MainActor (NetworkAttachmentState?) -> Void

    /// What recovery is after: from the first event that found a network
    /// chosen, until one finds none. Recovery reports the device exactly while
    /// it has one.
    private var goal: NetworkAttachmentGoal? {
        didSet { oldValue?.abandon() }
    }

    /// What recovery last reported for the device: ``current`` as the last
    /// ``publish()`` found it.
    private var reported: NetworkAttachmentState?

    private var isActive = false

    package init(
        vmName: String,
        device: any NetworkDeviceControlling,
        interfaces: any BridgedInterfaceProviding,
        linkObserver: any NetworkLinkObserving,
        vmnetNetworks: VmnetSessionNetworks,
        entitlements: EntitlementService,
        clock: any EngineClock = makePlatformEngineClock(),
        isEligible: @escaping @MainActor () -> Bool,
        choice: @escaping @MainActor () -> NetworkChoice?,
        onAttachmentChange: @escaping @MainActor (NetworkAttachmentState?) -> Void
    ) {
        self.vmName = vmName
        self.device = device
        self.interfaces = interfaces
        self.linkObserver = linkObserver
        self.vmnetNetworks = vmnetNetworks
        self.entitlements = entitlements
        self.clock = clock
        self.isEligible = isEligible
        self.choice = choice
        self.onAttachmentChange = onAttachmentChange
    }

    /// Starts link observation, and attaches with fresh attempts. Called again
    /// on each resume of the same session.
    func activate() {
        if !isActive {
            isActive = true
            linkObserver.start { [weak self] in self?.hostLinkChanged() }
        }
        attach(for: .activation)
    }

    package func stop() {
        isActive = false
        linkObserver.stop()
        goal = nil
    }

    /// The device's attachment is gone without recovery detaching it: VZ's
    /// attachment-disconnect callback, which `VZVirtualMachineDelegate.h`
    /// documents as the network interface failing to start, or an install
    /// whose build found nothing. Never surfaced as a VM error; the answer is
    /// the goal's next attempt, while it has one.
    func attachmentWasDisconnected(error: any Error) {
        Self.logger.log(
            .warning,
            "Network attachment for '\(self.vmName, privacy: .public)' disconnected: \(error.localizedDescription, privacy: .public)"
        )
        // Ahead of the guards: the attachment is already gone, and the
        // device's mirror must say so even when this session isn't eligible
        // to reattach right now.
        device.attachmentWasDisconnected()
        defer { publish() }
        // An attempt runs only while the device is detached, so one under way
        // already answers this.
        guard isEligible(), let goal, !goal.isAttempting else { return }
        scheduleNextAttempt(at: goal)
    }

    /// A live mode or interface edit reached the persisted configuration.
    func configurationChanged() {
        attach(for: .configurationChange)
    }

    /// The user's Reconnect.
    func reconnect() {
        attach(for: .reconnect)
    }

    /// Follows the choice to another plan when the host's links now resolve it
    /// to one. A link change that leaves the plan as it was earns nothing:
    /// Kernova's own vmnet attach posts several, for the `vmenetN` and
    /// `bridgeN` interfaces it brings up.
    private func hostLinkChanged() {
        guard isEligible(), let goal, let choice = choice(),
            let next = NetworkAttachmentGoal(resolve(choice), replacing: goal)
        else { return }
        pursue(next, on: "host link change")
        publish()
    }

    /// Gives the user's choice fresh attempts, the first of them now.
    private func attach(for cause: NetworkAttachmentGoal.Cause) {
        // The guest is not executing, or is being stopped: the next activation
        // answers this.
        guard isActive, isEligible() else { return }
        defer { publish() }
        guard let choice = choice() else {
            // The picker disables None while the VM runs — a session losing its
            // network device mid-flight has no supported path here.
            Self.logger.log(
                .warning,
                "Network recovery for '\(self.vmName, privacy: .public)' found no network choice — leaving the attachment alone"
            )
            goal = nil
            return
        }
        pursue(NetworkAttachmentGoal(resolve(choice), for: cause), on: cause.rawValue)
    }

    private func resolve(_ choice: NetworkChoice) -> NetworkAttachmentPlan? {
        choice.plan(entitlements: entitlements, interfaces: interfaces, holding: device.currentPlan)
    }

    private func pursue(_ next: NetworkAttachmentGoal, on trigger: String) {
        goal = next
        attempt(next, on: trigger)
    }

    /// Puts the device on `goal`'s plan, or detaches it and goes on to
    /// materialize the plan's network or wait for the next attempt.
    private func attempt(_ goal: NetworkAttachmentGoal, on trigger: String) {
        guard device.currentPlan != goal.plan else { return }
        if let plan = goal.plan, apply(plan, on: trigger) { return }
        // A refused apply leaves the previous attachment live, and a choice
        // this build can't attach leaves whatever was there: either is a
        // network the user didn't choose, so the device detaches
        // (docs/NETWORKING.md).
        if device.currentPlan != nil { device.detach() }
        if let selection = goal.plan?.vmnetSelection {
            materialize(selection, for: goal)
        } else {
            scheduleNextAttempt(at: goal)
        }
    }

    private func apply(_ plan: NetworkAttachmentPlan, on trigger: String) -> Bool {
        let applied = device.apply(plan)
        if applied {
            Self.logger.log(
                .notice,
                "Attached network for '\(self.vmName, privacy: .public)' (\(String(describing: plan), privacy: .public), on \(trigger, privacy: .public))"
            )
        } else {
            Self.logger.log(
                .warning,
                "Could not attach network for '\(self.vmName, privacy: .public)' (\(String(describing: plan), privacy: .public) refused, on \(trigger, privacy: .public))"
            )
        }
        return applied
    }

    /// Carries `goal`'s attempt on through materializing `selection`: the
    /// device refuses a vmnet plan until its network exists.
    private func materialize(_ selection: VmnetNetworkSelection, for goal: NetworkAttachmentGoal) {
        goal.attemptBegan(
            Task { [weak self, vmnetNetworks] in
                let hold = await vmnetNetworks.materializeNetwork(for: selection)
                guard !Task.isCancelled, let self else { return }
                // The apply joins the network the hold keeps until then.
                withExtendedLifetime(hold) {
                    self.materializationEnded(succeeded: hold != nil, for: goal)
                }
            })
    }

    private func materializationEnded(succeeded: Bool, for goal: NetworkAttachmentGoal) {
        goal.attemptEnded()
        defer { publish() }
        guard isEligible() else { return }
        if succeeded, let plan = goal.plan, apply(plan, on: "vmnet network materialized") { return }
        scheduleNextAttempt(at: goal)
    }

    /// Spends `goal`'s next delay on another attempt, or leaves the device
    /// detached once none is left.
    private func scheduleNextAttempt(at goal: NetworkAttachmentGoal) {
        guard let delay = goal.spendDelay() else { return }
        goal.attemptBegan(
            clock.schedule(after: delay) { @MainActor [weak self] in
                guard !Task.isCancelled, let self else { return }
                self.delayEnded(for: goal)
            })
    }

    private func delayEnded(for goal: NetworkAttachmentGoal) {
        goal.attemptEnded()
        defer { publish() }
        guard isEligible(), let choice = choice() else { return }
        if let next = NetworkAttachmentGoal(resolve(choice), replacing: goal) {
            pursue(next, on: "retry")
        } else {
            attempt(goal, on: "retry")
        }
    }

    /// The device as recovery holds it now — derived from the device and the
    /// goal, never stored, so a report cannot say recovery is retrying once
    /// nothing is scheduled.
    private var current: NetworkAttachmentState? {
        guard let goal else { return nil }
        if let plan = device.currentPlan { return .attached(plan) }
        return .detached(retrying: goal.isAttempting)
    }

    /// Reports ``current`` when it differs from the last report. Called once
    /// each event has settled, never between its steps.
    private func publish() {
        guard isActive else { return }
        let state = current
        guard state != reported else { return }
        reported = state
        Self.logger.log(
            .notice,
            "Network attachment for '\(self.vmName, privacy: .public)' is \(state.map { String(describing: $0) } ?? "untracked", privacy: .public)"
        )
        onAttachmentChange(state)
    }
}
