import Foundation
import KernovaAgentCore
import KernovaAgentHost
import KernovaCommandModel

/// Everything scoped to the lifetime of one `VZVirtualMachine`, so a session's
/// state is created and released as a unit rather than as loose fields a
/// teardown has to remember one by one.
///
/// ``VMInstance`` holds exactly one optional of this type: opening it begins a
/// session, ``tearDown()`` ends it. Objects that outlive a session by intent —
/// the agent hub, the transfer reporter, the clipboard —
/// belong to the instance and are handed to whatever session-scoped owner
/// publishes into them, so a service can do so without owning them.
@MainActor
@Observable
package final class VMSessionContext {
    // MARK: - Session

    /// The live VM's session — the isolation domain that alone calls into the
    /// `VZVirtualMachine` and its device objects.
    var session: (any VMSessionOperating)?

    /// When this session first settled running, `nil` until it has: a fact
    /// about this session, not the guest's uptime — a restore from a saved
    /// state starts a new session on a guest that ran before it.
    var runningSince: Date?

    /// Security-scoped access grants this session holds, opened before the
    /// configuration build and drained in ``tearDown()``.
    @ObservationIgnored let fileAccess = RuntimeFileAccess()

    // MARK: - Serial Console

    var serialInputPipe: Pipe?
    var serialOutputPipe: Pipe?

    @ObservationIgnored var serialLogWriter: SerialLogWriter?

    /// Host-side AF_UNIX relay exposing the serial port to an external terminal.
    ///
    /// Created once per running session and captured by the output readability
    /// handler; it only binds a socket while started.
    @ObservationIgnored var serialSocketRelay: SerialSocketRelay?

    // MARK: - Agent Transport

    /// The VM's agent hub, whose transport this session's teardown detaches.
    @ObservationIgnored let agentHub: AgentHub

    /// Whether this session attached the hub a transport: a channel to the
    /// Kernova agents, which a session without a socket device never has.
    var hasAgentTransport = false

    // MARK: - Guest Agent

    /// `true` when this session cold-booted a guest that runs no Kernova
    /// agent — macOS Recovery, or the macOS installer.
    let bootedWithoutAgents: Bool

    /// Whether this session shows its guest's agents and waits for those it
    /// expects: once it has a channel to them, and — in a session
    /// ``bootedWithoutAgents`` — once an agent has connected, since the guest
    /// can restart into a system that runs them within the session.
    var reachesAgents: Bool {
        hasAgentTransport && (!bootedWithoutAgents || !observedAgents.isEmpty)
    }

    /// The agent scopes the absence watchdog has warned about: each joins when
    /// its absence outlasts its allowance, and leaves once ``MissingAgentRule``
    /// stops finding it missing, so its next absence gets an allowance of its
    /// own. Kept through ``tearDown()``: the run's end reads it with
    /// ``observedAgents``.
    var warnedAgentScopes: Set<GuestAgentScope> = []

    /// What each scope's newest peer reported this session, a scope absent
    /// until one connects: what the session knows whether or not the write
    /// recording it landed, and — once the session ends — what replaces the
    /// committed records.
    var observedAgents: [GuestAgentScope: GuestAgentSighting] = [:]

    /// The ``AwayPeer/order``s of the agent hub's away peers relaunching into
    /// an update whose rollback window passed before they returned: every
    /// surface reads them as no longer relaunching.
    var lapsedRelaunches: Set<UInt64> = []

    /// The external file references this session's boot found moved, and
    /// where to — what its configuration build reads
    /// (`VMInstance.effectiveConfiguration`).
    @ObservationIgnored var heals: [ExternalReferenceHeal] = []

    /// When the guest last began running — the session's start until it first
    /// does — or, in a session ``bootedWithoutAgents``, when its first agent
    /// connected, if later. No absence counts from before it, so neither a
    /// bring-up, a pause nor the stretch before the guest ran its agents
    /// counts against one.
    @ObservationIgnored var agentAbsenceFloor: CoreInstant

    /// The absence watchdog's timer, armed for ``agentAbsenceTimerDeadline``.
    @ObservationIgnored var agentAbsenceTimer: Task<Void, Never>?

    /// The deadline ``agentAbsenceTimer`` sleeps until; `nil` while unarmed.
    @ObservationIgnored var agentAbsenceTimerDeadline: CoreInstant?

    /// Bumped by every arm and every cancel, so a watchdog task that finished
    /// sleeping just before a cancel-and-re-arm can tell it has been disowned.
    ///
    /// A task holds the generation it was armed with *and* the context it was
    /// armed on; only a task matching both may act. The generation alone is an
    /// ABA test across sessions — each context starts counting at zero — and
    /// identity alone is one within a session, so a stale task would otherwise
    /// fire `.expectedMissing` before its successor's deadline and clear that
    /// successor's slot on the way out.
    @ObservationIgnored var agentAbsenceTimerGeneration: UInt64 = 0

    // MARK: - Network Attachment Recovery

    /// This session's view of the app-managed vmnet networks, adopted from
    /// the configuration build and held until ``tearDown()``: the VM's own
    /// networks live exactly as long as a view of its own does.
    @ObservationIgnored var vmnetNetworks: VmnetSessionNetworks?

    /// Keeps the live network attachment realizing the configured mode;
    /// created with the `VZVirtualMachine` for network-enabled VMs, activated
    /// once the session reaches `.running`, torn down with the session.
    @ObservationIgnored package var networkAttachmentCoordinator: NetworkAttachmentCoordinator?

    /// The live network device as attachment recovery last reported it,
    /// `nil` while recovery reports nothing.
    package var networkAttachment: NetworkAttachmentState?

    // MARK: - Runtime Removable Media

    /// USB mass storage devices currently attached on the XHCI controller.
    ///
    /// One entry per item in `configuration.removableMedia` while the VM is
    /// running.
    var liveRemovableMedia: [RemovableMediaDeviceInfo] = []

    // MARK: - Directory Sharing

    /// The share a macOS guest's automount device carries: what the boot
    /// built it with, then what each live swap installed; `nil` when the
    /// session has no such device.
    var directoryShare: MacOSDirectoryShare?

    // MARK: - Initializer

    /// A session beginning at `now`.
    init(bootedWithoutAgents: Bool, agentHub: AgentHub, now: CoreInstant) {
        self.bootedWithoutAgents = bootedWithoutAgents
        self.agentHub = agentHub
        agentAbsenceFloor = now
    }

    // MARK: - Teardown

    /// Releases everything this session holds, in the one order that is
    /// load-bearing: listeners come off the session's device before the session
    /// itself goes, and the session is released before the security scopes its
    /// file descriptors were opened under.
    func tearDown() {
        networkAttachmentCoordinator?.stop()
        networkAttachmentCoordinator = nil
        networkAttachment = nil
        detachAgentTransport()
        stopSerialReading()
        cancelAgentAbsenceWatchdog()
        lapsedRelaunches = []
        serialInputPipe = nil
        serialOutputPipe = nil
        liveRemovableMedia = []
        directoryShare = nil
        // Releasing the session releases the actor, its delegate adapter, and
        // the `VZVirtualMachine`; the boot paths' file-lock retry covers the
        // lagging deallocation of the VM's advisory locks.
        session = nil
        vmnetNetworks = nil
        fileAccess.releaseAll()
    }

    // MARK: - Serial Console I/O

    func stopSerialReading() {
        serialOutputPipe?.fileHandleForReading.readabilityHandler = nil
        serialSocketRelay?.stop()
        serialSocketRelay = nil
        serialLogWriter?.close()
        serialLogWriter = nil
    }

    // MARK: - Agent Transport Lifecycle

    /// Detaches the agent hub's transport, which unbinds its listener from the
    /// session's socket device and ends every connection it accepted.
    ///
    /// The transport retains the session until its listener is unbound, so
    /// releasing the session here cannot leave the port bound to a released
    /// delegate.
    func detachAgentTransport() {
        agentHub.detach()
    }

    // MARK: - Agent Absence Watchdog

    /// Cancels the agent absence watchdog's timer if armed.
    ///
    /// Leaves ``warnedAgentScopes`` and ``lapsedRelaunches`` as they are.
    func cancelAgentAbsenceWatchdog() {
        // Bumping disowns a task whose sleep already elapsed, which a bare
        // `cancel()` cannot reach.
        agentAbsenceTimerGeneration &+= 1
        agentAbsenceTimer?.cancel()
        agentAbsenceTimer = nil
        agentAbsenceTimerDeadline = nil
    }
}
