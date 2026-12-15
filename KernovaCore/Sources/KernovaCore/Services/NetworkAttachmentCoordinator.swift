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
    /// No attachment. `retrying` is whether recovery holds an attempt of its
    /// own — the attach ladder's next rung, or the network's materialization —
    /// so that it reconciles again with no further event.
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

/// The attaches recovery has made toward one plan, and so what it may still
/// spend on it.
///
/// Every attach is counted here, and only a ladder for another plan, an
/// attachment that held, or a cause outside recovery starts the count over: an
/// attach changes host links itself — its `vmenet` and `bridge` interfaces
/// each post one — so an event recovery can cause never refills what its
/// attaches spend.
private struct AttachLadder {
    let plan: NetworkAttachmentPlan?
    /// The wait before each attach after the first.
    private let delays: [TimeInterval]
    private var attaches = 0
    /// When the last attach was made, `nil` once its attachment is gone.
    private var attachedAt: EngineInstant?

    init(plan: NetworkAttachmentPlan?, delays: [TimeInterval]) {
        self.plan = plan
        self.delays = delays
    }

    /// How long to wait before the next attach — zero for the first — or `nil`
    /// once the ladder is spent.
    var nextDelay: TimeInterval? {
        guard attaches > 0 else { return 0 }
        return attaches <= delays.count ? delays[attaches - 1] : nil
    }

    mutating func recordAttach(at now: EngineInstant) {
        attaches += 1
        attachedAt = now
    }

    /// The attachment is gone. VZ accepts an attach before it has succeeded
    /// and reports the failure as this same disconnect, so one that outlasted
    /// the longest wait counts as having held, and starts the count over:
    /// reattaching at once is then never faster than the ladder at its slowest.
    mutating func recordDisconnect(at now: EngineInstant) {
        guard let attachedAt else { return }
        self.attachedAt = nil
        if let longest = delays.max(), attachedAt.seconds(to: now) > longest { attaches = 0 }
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

    /// The wait, in seconds, before each attach after the first toward one
    /// plan. Once they are spent, recovery attaches again only for another
    /// plan, a configuration change, an activation or the user's Reconnect.
    static let defaultRetryDelays: [TimeInterval] = [1, 2, 4, 8]

    /// Reattempt cadence, in seconds, after a failed vmnet materialization
    /// while a session on a vmnet network sits detached. The NetworkSharing
    /// daemon publishes no recovery notification, so attempts pace themselves —
    /// bounded like the attach ladder; a later reconcile trigger re-enters.
    static let defaultVmnetRematerializeDelays: [TimeInterval] = [8, 16, 32]

    private let vmName: String
    private let device: any NetworkDeviceControlling
    private let interfaces: any BridgedInterfaceProviding
    private let linkObserver: any NetworkLinkObserving
    private let vmnetNetworks: VmnetSessionNetworks
    /// What this build authorizes, which decides how each network the user
    /// chooses is attached (``EntitlementService/realization(of:)``).
    private let entitlements: EntitlementService
    private let retryDelays: [TimeInterval]
    private let vmnetRematerializeDelays: [TimeInterval]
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

    /// `true` while the device is detached.
    var isPending: Bool {
        guard case .detached? = current else { return false }
        return true
    }

    private var isActive = false
    private var ladder: AttachLadder
    /// The ladder's next attach, scheduled only while the device is detached.
    private var retryTask: Task<Void, Never>?
    private var vmnetMaterializationTask: Task<Void, Never>?
    /// The network the in-flight materialization serves — a live switch to
    /// another vmnet network must supersede it, not be swallowed by the
    /// single-flight guard.
    private var vmnetMaterializationSelection: VmnetNetworkSelection?
    /// Identifies the current materialization task, so a superseded
    /// (cancelled) task resuming late cannot clear its replacement's handle.
    private var vmnetMaterializationGeneration = 0

    package init(
        vmName: String,
        device: any NetworkDeviceControlling,
        interfaces: any BridgedInterfaceProviding,
        linkObserver: any NetworkLinkObserving,
        vmnetNetworks: VmnetSessionNetworks,
        entitlements: EntitlementService,
        retryDelays: [TimeInterval] = NetworkAttachmentCoordinator.defaultRetryDelays,
        vmnetRematerializeDelays: [TimeInterval] =
            NetworkAttachmentCoordinator.defaultVmnetRematerializeDelays,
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
        self.retryDelays = retryDelays
        self.ladder = AttachLadder(plan: nil, delays: retryDelays)
        self.vmnetRematerializeDelays = vmnetRematerializeDelays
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
        cancelRetry()
        vmnetMaterializationTask?.cancel()
        vmnetMaterializationTask = nil
        vmnetMaterializationSelection = nil
    }

    /// The device's attachment is gone without recovery detaching it: VZ's
    /// attachment-disconnect callback, which `VZVirtualMachineDelegate.h`
    /// documents as the network interface failing to start, or an install
    /// whose build found nothing. Never surfaced as a VM error; the answer is
    /// to reattach, as the ladder paces it.
    func attachmentWasDisconnected(error: any Error) {
        Self.logger.log(
            .warning,
            "Network attachment for '\(self.vmName, privacy: .public)' disconnected: \(error.localizedDescription, privacy: .public)"
        )
        // Ahead of the guards: the attachment is already gone, and the
        // device's mirror must say so even when this session isn't eligible
        // to reattach right now.
        device.attachmentWasDisconnected()
        guard isActive else { return }
        ladder.recordDisconnect(at: clock.now)
        reconcile(on: .disconnect)
    }

    /// A live mode or interface edit reached the persisted configuration.
    func configurationChanged() {
        guard isActive else { return }
        reconcile(on: .configurationChange)
    }

    /// The user's Reconnect: attaches now, with the whole ladder behind it.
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
        /// The ladder's scheduled attach came due.
        case retry

        /// Whether recovery's own attaches can never cause it, so that it
        /// starts the ladder over.
        var isOutsideRecovery: Bool {
            switch self {
            case .activation, .configurationChange, .reconnect: true
            case .disconnect, .hostLinkChange, .materialization, .retry: false
            }
        }
    }

    private func reconcile(on trigger: Trigger) {
        defer { publish() }
        // The guest is not executing, or is being stopped: the trigger is
        // dropped, and the next activation — or a later trigger — reconciles.
        guard isEligible() else {
            cancelRetry()
            return
        }

        guard let choice = choice() else {
            // The picker disables None while the VM runs — a session losing its
            // network device mid-flight has no supported path here.
            Self.logger.log(
                .warning,
                "Network reconcile for '\(self.vmName, privacy: .public)' found no network choice — leaving the attachment alone"
            )
            cancelRetry()
            tracksDevice = false
            return
        }
        tracksDevice = true

        let desired = choice.plan(entitlements: entitlements, interfaces: interfaces, holding: device.currentPlan)
        if trigger.isOutsideRecovery || ladder.plan != desired {
            cancelRetry()
            ladder = AttachLadder(plan: desired, delays: retryDelays)
        }
        guard device.currentPlan != desired else { return }
        guard let desired else {
            // This build can't attach the choice, and what is attached is a
            // network the user didn't choose (docs/NETWORKING.md).
            device.detach()
            return
        }
        if trigger == .retry || ladder.nextDelay == 0 {
            attach(desired, on: trigger)
        } else if retryTask == nil {
            scheduleRetry()
        }
    }

    /// Puts the device on `plan`, or leaves it detached with what would attach
    /// it under way.
    private func attach(_ plan: NetworkAttachmentPlan, on trigger: Trigger) {
        if device.apply(plan) {
            ladder.recordAttach(at: clock.now)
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
            // Refused for want of the network, so nothing reached the host and
            // the ladder is unspent.
            ensureVmnetMaterialization(of: selection)
        } else {
            ladder.recordAttach(at: clock.now)
            scheduleRetry()
        }
    }

    /// Drives the app's vmnet network toward materialized while a session in
    /// a vmnet-backed mode sits detached, reconciling the moment it is ready.
    private func ensureVmnetMaterialization(of selection: VmnetNetworkSelection) {
        if vmnetMaterializationTask != nil {
            guard vmnetMaterializationSelection != selection else { return }
            vmnetMaterializationTask?.cancel()
            vmnetMaterializationTask = nil
        }
        vmnetMaterializationSelection = selection
        vmnetMaterializationGeneration += 1
        let generation = vmnetMaterializationGeneration
        vmnetMaterializationTask = Task {
            [weak self, clock, vmnetNetworks, vmnetRematerializeDelays] in
            var attempt = 0
            while !Task.isCancelled {
                guard let coordinator = self, coordinator.isActive, coordinator.isPending else {
                    break
                }
                if let hold = await vmnetNetworks.materializeNetwork(for: selection) {
                    self?.clearMaterializationTask(generation: generation)
                    // The reconcile's apply joins the network; one the choice
                    // has since left goes with the hold.
                    withExtendedLifetime(hold) {
                        if let coordinator = self, coordinator.isActive {
                            coordinator.reconcile(on: .materialization)
                        }
                    }
                    return
                }
                guard attempt < vmnetRematerializeDelays.count else { break }
                do { try await clock.sleep(for: vmnetRematerializeDelays[attempt]) } catch { break }
                attempt += 1
            }
            self?.clearMaterializationTask(generation: generation)
            self?.publish()
        }
    }

    /// Clears the in-flight materialization handle — only if it still belongs
    /// to the task of `generation`, so a superseded (cancelled) task resuming
    /// late cannot drop its replacement's handle.
    private func clearMaterializationTask(generation: Int) {
        guard vmnetMaterializationGeneration == generation else { return }
        vmnetMaterializationTask = nil
        vmnetMaterializationSelection = nil
    }

    private func scheduleRetry() {
        guard let delay = ladder.nextDelay else { return }
        retryTask = clock.schedule(after: delay) { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.retryTask = nil
            self.reconcile(on: .retry)
        }
    }

    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
    }

    /// The device as recovery holds it now — derived from the device and the
    /// attempts recovery has in flight, never stored, so a report cannot say
    /// recovery is retrying once nothing is scheduled.
    private var current: NetworkAttachmentState? {
        guard tracksDevice else { return nil }
        if let plan = device.currentPlan { return .attached(plan) }
        return .detached(retrying: retryTask != nil || vmnetMaterializationTask != nil)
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
    /// The in-flight vmnet materialization, for event-driven test waits.
    var vmnetMaterializationTaskForTesting: Task<Void, Never>? { vmnetMaterializationTask }
    #endif
}
