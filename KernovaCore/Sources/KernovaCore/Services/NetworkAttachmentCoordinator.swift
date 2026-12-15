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
    /// No attachment.
    case detached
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

/// How far apart recovery's attempts to attach one plan are: each wait is twice
/// the last, up to ``longestWait``, which then repeats.
///
/// Only another plan, an attachment that held, or a cause outside recovery
/// starts it over: an attach changes host links itself — its `vmenet` and
/// `bridge` interfaces each post one — so an event recovery can cause never
/// shortens a wait.
private struct AttachPace {
    static let firstWait: TimeInterval = 1
    /// Before macOS 27.3, each vmnet attach that fails leaves an interface
    /// behind until the Mac restarts, and with 137 of them no guest's attach is
    /// answered (measured 2026-12-14 on 26.7.4; on 27.3, 200 failures left
    /// none). Hourly, one VM takes days to get there.
    static let longestWait: TimeInterval = 3600

    let plan: NetworkAttachmentPlan?
    private var lastAttemptAt: EngineInstant?
    /// The least time from the last attempt to the next.
    private var spacing = Self.firstWait

    init(plan: NetworkAttachmentPlan?) { self.plan = plan }

    /// How long the next attempt still has to wait: not at all for the first.
    func wait(at now: EngineInstant) -> TimeInterval {
        guard let lastAttemptAt else { return 0 }
        return max(0, spacing - lastAttemptAt.seconds(to: now))
    }

    mutating func recordAttempt(at now: EngineInstant) {
        if lastAttemptAt != nil { spacing = min(spacing * 2, Self.longestWait) }
        lastAttemptAt = now
    }

    /// The attachment the last attempt made is gone. VZ accepts an attach
    /// before it has succeeded and reports the failure as this same
    /// disconnect, so only one that outlasted the longest wait held.
    mutating func recordDisconnect(at now: EngineInstant) {
        guard let lastAttemptAt, lastAttemptAt.seconds(to: now) > Self.longestWait else { return }
        self = Self(plan: plan)
    }
}

/// Keeps one VM session's live network attachment realizing the mode the user
/// chose — across VZ's attachment-disconnect callback, a boot or restore that
/// came up detached, host link changes, live mode/interface edits, and the
/// user's Reconnect.
///
/// Recovery only narrows exposure (docs/NETWORKING.md): after each reconcile
/// the device is on the plan ``NetworkChoice/plan(entitlements:interfaces:holding:)``
/// answers, or detached while that plan can't attach. A Bridged VM whose
/// interface is gone is on its own NAT network, never on another interface's
/// network.
///
/// Created by the bring-up alongside the `VZVirtualMachine`, and activated on
/// every edge where the session's guest begins to run. Reconciliation is
/// gated through `isEligible` to a guest that executes with no stop pending —
/// Kernova's choice to keep attachment churn away from a guest a boot, a
/// restore, a pause or a state save holds still; runtime attachment swaps
/// themselves carry no VZ state precondition. A trigger dropped while it is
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

    /// Whether recovery reports the device: from the first reconcile that
    /// found a network chosen, until one finds none.
    private var tracksDevice = false

    /// What recovery last reported for the device: ``current`` as the last
    /// ``publish()`` found it.
    private var reported: NetworkAttachmentState?

    private var isActive = false
    private var pace = AttachPace(plan: nil)
    /// What will have a detached device attach next: the wait before the next
    /// attempt, or its network being made.
    private var nextStep: Task<Void, Never>?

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

    /// Starts link observation and reconciles once. Idempotent — each resume
    /// re-activates the same session and just re-reconciles.
    func activate() {
        if !isActive {
            isActive = true
            linkObserver.start { [weak self] in self?.hostLinkChanged() }
        }
        reconcile(on: .activation)
    }

    package func stop() {
        isActive = false
        linkObserver.stop()
        cancelNextStep()
    }

    /// The device's attachment is gone without recovery detaching it: VZ's
    /// attachment-disconnect callback, which `VZVirtualMachineDelegate.h`
    /// documents as the network interface failing to start, or an install
    /// whose build found nothing. Never surfaced as a VM error; the answer is
    /// to reattach, as ``AttachPace`` spaces it.
    func attachmentWasDisconnected(error: any Error) {
        Self.logger.log(
            .warning,
            "Network attachment for '\(self.vmName, privacy: .public)' disconnected: \(error.localizedDescription, privacy: .public)"
        )
        // Ahead of the guards: the attachment is already gone, and the
        // device's mirror must say so even when this session isn't eligible
        // to reattach right now.
        if device.currentPlan != nil { pace.recordDisconnect(at: clock.now) }
        device.attachmentWasDisconnected()
        guard isActive else { return }
        reconcile(on: .disconnect)
    }

    /// A live mode or interface edit reached the persisted configuration.
    func configurationChanged() {
        guard isActive else { return }
        reconcile(on: .configurationChange)
    }

    /// The user's Reconnect: attaches now, and starts the waits over.
    func reconnect() {
        guard isActive else { return }
        reconcile(on: .reconnect)
    }

    private func hostLinkChanged() {
        guard isActive else { return }
        reconcile(on: .hostLinkChange)
    }

    /// What has recovery look at the device again.
    private enum Trigger: String {
        case activation
        case configurationChange = "configuration change"
        case reconnect
        case disconnect
        case hostLinkChange = "host link change"
        case materialization = "vmnet network materialized"
        case materializationFailure = "vmnet network not materialized"
        /// The wait before the next attempt ended.
        case retry

        /// Whether recovery's own attaches can never cause it, so that it
        /// starts the waits over.
        var isOutsideRecovery: Bool {
            switch self {
            case .activation, .configurationChange, .reconnect: true
            case .disconnect, .hostLinkChange, .materialization, .materializationFailure, .retry: false
            }
        }

        /// Whether it is what the next attempt was waiting for.
        var isAttemptDue: Bool { self == .retry || self == .materialization }
    }

    private func reconcile(on trigger: Trigger) {
        defer { publish() }
        // The guest is not executing, or is being stopped: the trigger is
        // dropped, and the next activation — or a later trigger — reconciles.
        guard isEligible() else {
            cancelNextStep()
            return
        }

        guard let choice = choice() else {
            // The picker disables None while the VM runs — a session losing its
            // network device mid-flight has no supported path here.
            Self.logger.log(
                .warning,
                "Network reconcile for '\(self.vmName, privacy: .public)' found no network choice — leaving the attachment alone"
            )
            cancelNextStep()
            tracksDevice = false
            return
        }
        tracksDevice = true

        let desired = choice.plan(entitlements: entitlements, interfaces: interfaces, holding: device.currentPlan)
        if trigger.isOutsideRecovery || pace.plan != desired {
            cancelNextStep()
            pace = AttachPace(plan: desired)
        }
        guard device.currentPlan != desired else { return }
        guard let desired else {
            // This build can't attach the choice, and what is attached is a
            // network the user didn't choose (docs/NETWORKING.md).
            device.detach()
            return
        }
        guard nextStep == nil else { return }
        if trigger.isAttemptDue || pace.wait(at: clock.now) == 0 {
            attach(desired, on: trigger)
        } else {
            scheduleRetry()
        }
    }

    /// Puts the device on `plan`, or leaves it detached with what would attach
    /// it under way.
    private func attach(_ plan: NetworkAttachmentPlan, on trigger: Trigger) {
        pace.recordAttempt(at: clock.now)
        if device.apply(plan) {
            Self.logger.log(
                .notice,
                "Attached network for '\(self.vmName, privacy: .public)' (\(String(describing: plan), privacy: .public), on \(trigger.rawValue, privacy: .public))"
            )
            return
        }
        Self.logger.log(
            .warning,
            "Could not attach network for '\(self.vmName, privacy: .public)' (\(String(describing: plan), privacy: .public) refused, on \(trigger.rawValue, privacy: .public))"
        )
        // A refused apply leaves the previous attachment live, on a network the
        // user didn't choose (docs/NETWORKING.md).
        if device.currentPlan != nil { device.detach() }
        if let selection = plan.vmnetSelection {
            materializeNetwork(selection)
        } else {
            scheduleRetry()
        }
    }

    /// Makes the network a vmnet attach was refused for want of, off the main
    /// actor, and reconciles once it is made or can't be.
    private func materializeNetwork(_ selection: VmnetNetworkSelection) {
        nextStep = Task { [weak self, vmnetNetworks] in
            let hold = await vmnetNetworks.materializeNetwork(for: selection)
            guard let self, !Task.isCancelled else { return }
            self.nextStep = nil
            // The reconcile's apply joins the network; one the choice has
            // since left goes with the hold.
            withExtendedLifetime(hold) {
                self.reconcile(on: hold == nil ? .materializationFailure : .materialization)
            }
        }
    }

    private func scheduleRetry() {
        nextStep = clock.schedule(after: pace.wait(at: clock.now)) { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.nextStep = nil
            self.reconcile(on: .retry)
        }
    }

    private func cancelNextStep() {
        nextStep?.cancel()
        nextStep = nil
    }

    /// The device as recovery holds it now, derived from the device and never
    /// stored.
    private var current: NetworkAttachmentState? {
        guard tracksDevice else { return nil }
        if let plan = device.currentPlan { return .attached(plan) }
        return .detached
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

    #if DEBUG
    /// What the next attempt waits on, for event-driven test waits.
    var nextStepForTesting: Task<Void, Never>? { nextStep }
    #endif
}
