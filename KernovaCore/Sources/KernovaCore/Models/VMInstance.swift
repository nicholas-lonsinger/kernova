import Foundation
import KernovaAgentCore
import KernovaAgentHost
import KernovaAgentRuntime
import KernovaClipboardItems
import KernovaCommandModel
import KernovaFileTree
import KernovaItemTransfer
import KernovaLogging
import KernovaPasteboard
import KernovaStaging
import KernovaTransferProgress
import KernovaWire

/// The VM display's current hosting location.
package enum VMDisplayMode: Sendable {
    /// Display is embedded in the main window's detail pane.
    case inline
    /// Display is in its own resizable window (not fullscreen).
    case popOut
    /// Display is in its own window in native macOS fullscreen.
    case fullscreen
    /// No display surface — the user closed the display window while the VM
    /// keeps running headless. `displayPreference` is retained so the next
    /// reopen uses the previous style.
    case hidden

    /// Whether a display window hosts the display.
    package var hasWindow: Bool {
        switch self {
        case .popOut, .fullscreen: true
        case .inline, .hidden: false
        }
    }
}

/// Which inline detail pane the user has chosen to view for a running VM.
///
/// Ignored when the VM is stopped (settings are always shown then).
package enum DetailPaneMode: Sendable {
    case display
    case settings
}

/// Runtime wrapper around a VM configuration, its backing virtual machine, and current status.
@MainActor
@Observable
package final class VMInstance {
    // MARK: - Properties

    package let instanceID: UUID

    /// The bundle this VM's state and machine files are written through,
    /// for the VM's whole life: a rename or a move of the bundle within its
    /// volume is followed in place (``VMBundle/relocate(to:)``).
    let bundle: VMBundle

    /// The configuration committed to the bundle, under the name the library
    /// gives the VM (``name``).
    package var configuration: VMConfiguration {
        var configuration = bundle.configuration
        if let assignedName { configuration.name = assignedName }
        return configuration
    }

    /// The name the library gives this VM (``VMLibrary/reassignNames()``),
    /// `nil` until a library lists it.
    private(set) var assignedName: String?

    /// Gives the VM `name`, what the library's assignment decided.
    func assignName(_ name: String) {
        guard assignedName != name else { return }
        assignedName = name
    }

    /// Kernova's own state for this VM, as committed to `host-state.json`.
    package var hostState: VMHostState { bundle.hostState }

    /// ``configuration`` and ``hostState`` as one value.
    var settings: VMSettings { VMSettings(configuration: configuration, hostState: hostState) }

    /// Where this VM is in its lifecycle, and the live session it holds.
    package let activity: VMActivity

    package var bundleURL: URL { bundle.url }

    /// Progress of the guest setup running for this VM — a macOS install,
    /// or a Linux installer image being fetched and verified.
    package var setupState: GuestSetupState?

    /// The named restore points this VM's bundle holds, as committed to
    /// `Snapshots/manifest.json`.
    package var snapshotManifest: VMSnapshotManifest { bundle.snapshotManifest }

    /// The host USB accessories this VM takes back on its own, as committed to
    /// `usb-accessories.json`.
    package var usbPairings: USBAccessoryPairingSet { bundle.usbPairings }

    /// The files of this VM's bundle that its last read refused — a
    /// snapshot's `config.json`, the pairings, or a state file a re-read met
    /// unreadable after the VM loaded.
    package var unreadableFiles: [UnreadableConfigFile] { bundle.unreadableFiles }

    /// Where this VM's display currently lives.
    ///
    /// `VMDisplayPlacementController` is the one writer, in step with the
    /// display windows it opens and closes. `.hidden` belongs to the session it
    /// is written in and reads `.inline` once that session ends, so a session's
    /// end writes nothing here: a window open across a Restart keeps the mode
    /// it put the VM in.
    package var displayMode: VMDisplayMode {
        get {
            switch displayPlacement {
            case .inline: .inline
            case .window(let fullscreen): fullscreen ? .fullscreen : .popOut
            case .headless(let sessionID): sessionID == liveSessionID ? .hidden : .inline
            }
        }
        set {
            switch newValue {
            case .inline: displayPlacement = .inline
            case .popOut: displayPlacement = .window(fullscreen: false)
            case .fullscreen: displayPlacement = .window(fullscreen: true)
            case .hidden: displayPlacement = liveSessionID.map { .headless(sessionID: $0) } ?? .inline
            }
        }
    }

    /// ``displayMode`` as written, a headless display with the session it
    /// belongs to.
    private var displayPlacement: DisplayPlacement = .inline

    private enum DisplayPlacement {
        case inline
        case window(fullscreen: Bool)
        case headless(sessionID: UUID)
    }

    package var detailPaneMode: DetailPaneMode = .display

    // MARK: - Clipboard Sharing

    /// This VM's clipboard over the guest agent's CLIPBOARD items, for the
    /// instance's whole life: its owner is the hub's.
    @ObservationIgnored let hubClipboard: HubClipboardService

    /// Where this VM's clipboard and drop producers publish, and the owner of the
    /// value below.
    ///
    /// One per VM rather than per connection: a promise a clipboard service
    /// published outlives that service, so a refusal belongs to the VM.
    @ObservationIgnored let clipboardTransfers: ClipboardTransferReporter

    /// Offers what is dropped on this VM's display to the agent hub's DROP
    /// console peer.
    @ObservationIgnored let dropService: HubDropService

    /// This VM's clipboard and drop transfer state — what runs, what just
    /// ended, and the refusal that stands — which every surface renders.
    ///
    /// Mirrored from ``clipboardTransfers`` because KernovaKit deploys to
    /// macOS 12 and cannot be `@Observable` itself.
    package private(set) var clipboardTransferReport: ClipboardTransferReport = .idle

    /// Routes a configuration write made under a permit for this VM through
    /// ``VMLibrary/updateConfiguration(_:mutate:)``, answering what that
    /// answers — ``VMEditPermit/updateConfiguration(_:)``.
    ///
    /// Wired by `VMLibrary.wireHooks(for:)`; `nil` for instances created
    /// outside a library.
    @ObservationIgnored
    var onUpdateConfiguration:
        (
            @MainActor (borrowing VMEditPermit, (inout VMConfiguration) -> Void)
                -> VMLibrary.SettingsWrite
        )?

    /// Routes a write of both halves of this VM's settings through
    /// ``VMLibrary/updateSettings(_:configuration:hostState:)`` —
    /// ``VMEditPermit/updateSettings(configuration:hostState:)``; wired
    /// alongside ``onUpdateConfiguration``.
    @ObservationIgnored
    var onUpdateSettings:
        (
            @MainActor (
                borrowing VMEditPermit, (inout VMConfiguration) -> Void,
                (inout VMHostState) -> Void
            ) -> VMLibrary.SettingsWrite
        )?

    /// Fired with the scopes of the agents that just connected current: agent
    /// hub peers now running the payload bundled for their install that were
    /// not before (``currentPeerScopes(arriving:to:)``), whichever peer of the
    /// install each is.
    ///
    /// What the guest-agent installer disk waits for
    /// (``VMConfiguration/recordCurrentAgents(_:of:in:)``).
    @ObservationIgnored var onCurrentAgentsArrived: (@MainActor (Set<GuestAgentScope>) -> Void)?

    /// Fired once a power-off has rested the VM: its guest-agent disk and the
    /// VM's copy of it go with the session.
    @ObservationIgnored var onGuestPoweredOff: (@MainActor () -> Void)?

    /// Fired when attachment recovery reports the live network device moved:
    /// a VM it put on an app-managed network is a guest whose address can be
    /// watched.
    @ObservationIgnored var onNetworkAttachmentChanged: (@MainActor () -> Void)?

    /// Reads how this VM's guest address stands
    /// (``GuestAddressObserver/reading(for:)``), which ``stateReport`` carries.
    ///
    /// Wired by `VMLibrary.wireHooks(for:)`; a VM no library holds has nothing
    /// that sees an address.
    @ObservationIgnored var readGuestAddress: (@MainActor (VMInstance) -> GuestAddressReading)?

    // MARK: - State Report

    /// This VM's state as every surface reports it.
    package var stateReport: VMStateReport {
        VMStateReport(
            lifecycle: lifecycle, heldByAnotherCopy: heldByAnotherCopy, network: reportedNetwork,
            agentStatus: agentPresentation?.status.kind,
            address: readGuestAddress?(self) ?? .unobservable(.notObservable))
    }

    /// This VM's state as every surface in the app shows it, its network
    /// notice closing the notes.
    package var statePresentation: VMStatePresentation {
        stateReport.presentation(networkNotice: networkAttachmentNotice?.message)
    }

    // MARK: - Session Projection

    /// What `scope`'s agent last reported on this VM: this session's when one
    /// connected, the committed record otherwise.
    ///
    /// The committed records are the scopes the last run that saw any agent
    /// saw: each run that sees an agent replaces them as it ends
    /// (``sessionDidEnd(_:)``).
    package func lastSeenAgent(_ scope: GuestAgentScope) -> GuestAgentSighting? {
        sessionContext?.observedAgents[scope] ?? configuration.lastSeenAgent(scope)
    }

    /// The version ``lastSeenAgent(_:)`` gives the session agent.
    package var lastSeenAgentVersion: String? { lastSeenAgent(.login)?.versionLabel }

    /// The scopes ``lastSeenAgent(_:)`` gives a record for.
    var seenAgentScopes: Set<GuestAgentScope> {
        Set(GuestAgentScope.allCases.filter { lastSeenAgent($0) != nil })
    }

    /// The committed configuration with what this session re-derived laid over
    /// it: the file references its boot healed, and what the guest's agents
    /// reported (``lastSeenAgent(_:)``).
    ///
    /// What a configuration build and every guest-version floor read, so each
    /// acts on what the session knows whether or not the write recording it
    /// landed.
    package var effectiveConfiguration: VMConfiguration {
        var config = configuration
        guard let context = sessionContext else { return config }
        for heal in context.heals {
            config.healExternalReference(heal.reference, movedTo: heal.path, bookmark: heal.bookmark)
        }
        for scope in GuestAgentScope.allCases { config.recordLastSeenAgent(lastSeenAgent(scope), scope) }
        return config
    }

    /// What every surface shows of the guest agents in this VM's session, from
    /// ``agentHubSnapshot``: `nil` until the session reaches its agents
    /// (``reachesGuestAgent``). The single read site for the UI and automation.
    package var agentPresentation: GuestAgentPresentation? {
        guard reachesGuestAgent else { return nil }
        return GuestAgentPresentation(hub: agentHubSnapshot, guestOS: configuration.guestOS)
    }

    /// Whether this VM's session shows its guest's agents
    /// (``VMSessionContext/reachesAgents``). Admission, and through
    /// ``agentPresentation`` every surface, decide the installer disk from it.
    var reachesGuestAgent: Bool { sessionContext?.reachesAgents ?? false }

    // MARK: - Agent Hub

    /// This VM's agent hub, for the instance's whole life: each session with a
    /// socket device attaches its transport, and the hub's peers outlive none.
    @ObservationIgnored package let agentHub: AgentHub

    /// The hub's latest snapshot, as it publishes it to the main actor —
    /// tagged with the transport attachment it was taken under.
    ///
    /// Peers arriving in this session whose payload is the one the host
    /// bundles for them fire ``onCurrentAgentsArrived`` with their scopes, and
    /// each connected peer is recorded by its scope (``recordHubPeers(_:)``).
    private var publishedHubSnapshot = AgentHubSnapshot.empty {
        didSet {
            let arrived = Self.currentPeerScopes(
                arriving: snapshot(oldValue, of: sessionContext), to: agentHubSnapshot)
            if !arrived.isEmpty { onCurrentAgentsArrived?(arrived) }
            if let sessionContext { recordHubPeers(sessionContext) }
        }
    }

    /// The hub's agents as every surface reads them: its latest snapshot when
    /// that was taken under this session's transport, and none otherwise — so
    /// what a transport detached before reported is never read with a later
    /// session.
    package var agentHubSnapshot: AgentHubSnapshot { snapshot(publishedHubSnapshot, of: sessionContext) }

    /// `snapshot` when it was taken under `context`'s transport
    /// (``VMSessionContext/agentAttachment``), and no agent otherwise.
    private func snapshot(_ snapshot: AgentHubSnapshot, of context: VMSessionContext?) -> AgentHubSnapshot {
        guard let context, snapshot.attachment == context.agentAttachment else { return .empty }
        return snapshot
    }

    /// Records what each scope's newest connected peer of `context`'s
    /// transport reports, and the guest OS version the newest peer reports:
    /// in the session at once, and in the configuration whenever it differs
    /// from the committed record.
    private func recordHubPeers(_ context: VMSessionContext) {
        let peers = snapshot(publishedHubSnapshot, of: context).peers
        for peer in peers.reversed() {
            context.observedAgents[GuestAgentScope(of: peer)] = GuestAgentSighting(peer)
        }
        let osVersion = peers.first { !$0.osVersion.isEmpty }?.osVersion
        commitAgentSightings(of: context, runEnded: false, osVersion: osVersion)
    }

    /// Brings the committed agent records up to what `context`'s run saw:
    /// each scope seen recorded as seen, and — once the run has ended, if it
    /// saw any agent — the records replaced by the scopes it saw. A run that
    /// saw no agent, as a boot into Recovery or a guest that never got far
    /// enough, leaves them be.
    private func commitAgentSightings(of context: VMSessionContext, runEnded: Bool, osVersion: String? = nil) {
        let replaces = runEnded && !context.observedAgents.isEmpty
        var records = configuration
        for scope in GuestAgentScope.allCases {
            let seen = context.observedAgents[scope]
            if seen != nil || replaces { records.recordLastSeenAgent(seen, scope) }
        }
        if let osVersion { records.lastSeenGuestOSVersion = osVersion }
        guard records != configuration else { return }
        recordObservation(runEnded ? "the agents the run saw" : "the agents' Hello") {
            _ = $0.updateConfiguration { config in
                for scope in GuestAgentScope.allCases {
                    config.recordLastSeenAgent(records.lastSeenAgent(scope), scope)
                }
                config.lastSeenGuestOSVersion = records.lastSeenGuestOSVersion
            }
        }
    }

    /// The scopes of the peers that stand current in `new` and did not in
    /// `old`: a new connection, or one the hub judged only once its bundles
    /// loaded. A peer's claim is fixed for its connection, so each turns
    /// current once at most.
    static func currentPeerScopes(arriving old: AgentHubSnapshot, to new: AgentHubSnapshot) -> Set<GuestAgentScope> {
        let known = Set(old.peers.filter { $0.standing == .current }.map(\.handle))
        return Set(
            new.peers.filter { $0.standing == .current && !known.contains($0.handle) }.map(GuestAgentScope.init(of:)))
    }

    #if DEBUG
    /// Lands `snapshot` as the hub's publish does, taken under the current
    /// session's transport; tests only.
    func publishAgentHubSnapshotForTesting(_ snapshot: AgentHubSnapshot) {
        var tagged = snapshot
        tagged.attachment = sessionContext?.agentAttachment
        publishedHubSnapshot = tagged
    }
    #endif

    /// The policy the hub sends `configuration`'s agents: LOGS exactly when it
    /// forwards guest logs, CLIPBOARD exactly when it shares the clipboard, its
    /// paste ceiling `maxPasteBytes` and whether passthrough runs, DROP and
    /// DRAG exactly when files move by drag and drop, and DISPLAY SCALE always,
    /// its scale following `followedBackingScale`
    /// (``VMConfiguration/displayScale(sizedBy:)``).
    static func agentHubPolicy(
        for configuration: VMConfiguration, maxPasteBytes: Int, followedBackingScale: CGFloat?
    ) -> PolicySnapshot {
        let displayScale = configuration.displayScale(
            sizedBy: followedBackingScale.map { .followedView(backingScale: $0) } ?? .storedResolution)
        return PolicySnapshot([
            FeaturePolicyValue(feature: .logs, enabled: configuration.agentLogForwardingEnabled),
            ClipboardPolicyValue(
                maxPasteBytes: UInt64(clamping: maxPasteBytes),
                passthrough: configuration.clipboardPassthroughIsEffective
            )
            .policy(enabled: configuration.clipboardSharingEnabled),
            FeaturePolicyValue(feature: .drop, enabled: configuration.dropFilesEnabled),
            FeaturePolicyValue(feature: .drag, enabled: configuration.dropFilesEnabled),
            DisplayScalePolicyValue(
                scale: UInt32(exactly: max(1, displayScale.rounded())) ?? 1
            )
            .policy,
        ])
    }

    /// The policy the hub sends this VM's agents under `configuration`, with the
    /// app-wide paste ceiling and the view the session's display follows.
    func agentHubPolicy(for configuration: VMConfiguration) -> PolicySnapshot {
        Self.agentHubPolicy(
            for: configuration, maxPasteBytes: preferences.clipboardMaxPasteBytes,
            followedBackingScale: sessionContext?.followedBackingScale)
    }

    /// DRAG's owner: the guest's drag offers, and their takes over this VM's
    /// display.
    @ObservationIgnored let dragOut: HubDragOut
    /// Where every pull of the guest's items lands.
    @ObservationIgnored private let itemSink: ItemSinkAdapter<POSIXTreeFileSystem>

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "VMInstance")

    package nonisolated var id: UUID { instanceID }
    /// What the VM goes by: the name the library gives it, its own in the
    /// library, or the one its bundle stores while no library lists it.
    package var name: String { assignedName ?? bundle.configuration.name }

    /// The app is terminating: every pull's landing is removed and every drag
    /// out of the guest retires, its promises withdrawn, before this returns,
    /// since the process exits before the pulls' own aborts would run.
    func abandonTransfersForTermination() {
        itemSink.discardForTermination()
        dragOut.endForTermination()
    }

    // MARK: - Network Attachment Recovery

    /// The live session's attachment recovery
    /// (``VMSessionContext/networkAttachmentCoordinator``).
    var networkAttachmentCoordinator: NetworkAttachmentCoordinator? {
        sessionContext?.networkAttachmentCoordinator
    }

    /// Records what attachment recovery reports for `context`'s network
    /// device.
    package func networkAttachmentReported(_ state: NetworkAttachmentState?, on context: VMSessionContext) {
        context.networkAttachment = state
        onNetworkAttachmentChanged?()
    }

    /// The live network device as attachment recovery last reported it,
    /// `nil` while it reports nothing.
    package var networkAttachment: NetworkAttachmentState? { sessionContext?.networkAttachment }

    /// The live network device's attachment as every surface reports it,
    /// `nil` while attachment recovery reports nothing.
    var reportedNetwork: VMNetworkAttachment? {
        networkAttachment.map { VMNetworkAttachment($0, joined: configuration.joinedNetwork) }
    }

    /// Whether attachment recovery acts on a trigger now — its coordinator's
    /// eligibility, and so whether Reconnect would do anything: while the
    /// guest runs (``VMLifecycle/guestRuns``). Every edge where that turns
    /// true reconciles (``guestBeganRunning()``), so a trigger dropped
    /// meanwhile is answered then.
    package var reconcilesNetworkAttachment: Bool { lifecycle.guestRuns }

    /// Has attachment recovery try the network the user chose now.
    package func reconnectNetwork() {
        networkAttachmentCoordinator?.reconnect()
    }

    // MARK: - Bundle Layout

    package var bundleLayout: VMBundleLayout { VMBundleLayout(bundleURL: bundleURL) }

    // MARK: - Preferences

    /// App-wide settings this session honors — today, the clipboard paste
    /// ceiling, which is app-wide rather than per-VM because it trades against
    /// *this Mac's* throughput and a `VMConfiguration` field would travel inside
    /// the bundle.
    ///
    /// Injected rather than read from `.shared` at the use site so a test can
    /// drive it without writing the real defaults domain.
    let preferences: AppPreferences

    /// What the app bundle ships: the version this host's Hello advertises,
    /// and the guest agents — the payloads the agent hub offers, and the
    /// installer image the VM can be handed.
    package let bundleProducts: AppBundleProducts

    // MARK: - Initializer

    /// A VM whose bundle is on disk, and whose clipboard publishes to and polls
    /// `hostPasteboard` and stages under `stagingRoot`.
    init(
        bundle: VMBundle, rest: VMLifecycle.Rest, preferences: AppPreferences,
        hostPasteboard: any ClipboardPasteboard, bundleProducts: AppBundleProducts,
        agentConnector: (any HostConnectionMaking)? = nil,
        stagingRoot: ProcessStagingRoot = ClipboardFileStaging.processRoot
    ) {
        self.bundleProducts = bundleProducts
        self.instanceID = bundle.configuration.id
        self.bundle = bundle
        self.activity = VMActivity(rest: rest)
        self.preferences = preferences
        let snapshots = AgentHubSnapshotRelay()
        let payloads = BundledGuestAgentPayloads(bundleProducts.guestAgents, guestOS: bundle.configuration.guestOS)
        let hubLogger = KernovaLogger(subsystem: "app.kernova", category: "AgentHub")
        let itemSink = ItemSinkAdapter(fileSystem: POSIXTreeFileSystem())
        self.itemSink = itemSink
        let clipboardTransfers = ClipboardTransferReporter()
        self.clipboardTransfers = clipboardTransfers
        let hubClipboard = HubClipboardService(
            pasteboard: hostPasteboard, gate: Self.clipboardOfferGate(for: bundle.configuration), sink: itemSink,
            stagingRoot: stagingRoot, stagingKey: bundle.configuration.id.uuidString,
            maxPasteBytes: { preferences.clipboardMaxPasteBytes }, reporter: clipboardTransfers
        ) { [snapshots] in snapshots.instance?.name ?? "VM" }
        self.hubClipboard = hubClipboard
        let dropService = HubDropService(stagingRoot: stagingRoot, reporter: clipboardTransfers)
        self.dropService = dropService
        let dragOut = HubDragOut(sink: itemSink, reporter: clipboardTransfers) { [snapshots] in
            snapshots.instance?.name ?? ""
        }
        self.dragOut = dragOut
        let itemLogger = KernovaLogger(subsystem: "app.kernova", category: "ItemSource")
        let itemRouter = ItemFeatureRouter<PeerHandle>(
            clipboard: hubClipboard.owner(), drop: dropService.owner, drag: dragOut.owner, logger: itemLogger)
        let items = ItemAdapters(
            source: ItemSourceAdapter(fileSystem: POSIXTreeFileSystem(), logger: itemLogger) {
                itemRouter.content($0, $1, $2, $3)
            },
            sink: itemSink, features: itemRouter.features)
        agentHub = AgentHub(
            connector: agentConnector
                ?? HostConnectionRuntime(
                    claim: PeerClaim(role: .host, versionLabel: bundleProducts.hostVersion),
                    scheduler: SystemScheduler(), payloadSource: payloads, items: items, logger: hubLogger),
            policy: Self.agentHubPolicy(
                for: bundle.configuration, maxPasteBytes: preferences.clipboardMaxPasteBytes,
                followedBackingScale: nil),
            payloads: payloads, logger: hubLogger,
            itemEvents: { itemRouter.deliver($0) }, publishingOn: .main
        ) { snapshot in
            MainActor.assumeIsolated { snapshots.instance?.publishedHubSnapshot = snapshot }
        }
        dropService.attach(agentHub)
        dragOut.hub = agentHub
        activity.owner = self
        snapshots.instance = self
        clipboardTransfers.onReportChanged = { [weak self] report in
            self?.clipboardTransferReport = report
        }
        hubClipboard.attach(agentHub)
    }

    deinit {
        agentHub.close()
    }

    // MARK: - VM Bundle Paths (forwarded from VMBundleLayout)

    /// ``VMConfiguration/effectiveStorageDisks(layout:)`` for this instance's bundle.
    package var effectiveStorageDisks: NamedList<StorageDisk> {
        configuration.effectiveStorageDisks(layout: bundleLayout)
    }

    /// The in-bundle (internal) disks, shown read-only in the delete sheet's
    /// "Removed with the VM" section.
    package var bundledStorageDisks: [StorageDisk] {
        effectiveStorageDisks.filter(\.isInternal)
    }

    /// `true` when `disk` is the only storage disk this VM has — the one a
    /// removal refuses, whichever file backs it.
    package func isSoleStorageDisk(_ disk: StorageDisk) -> Bool {
        let disks = effectiveStorageDisks
        return disks.count == 1 && disks[0].id == disk.id
    }

    /// `true` when a guest-agent installer disk is in this VM's
    /// `removableMedia` list (live-attached, pending attach, or cold).
    package var hasGuestAgentInstallerMounted: Bool {
        guestAgentInstallerAwaits != nil
    }

    /// The agent scopes the installer disk in this VM's `removableMedia` list
    /// still waits for; `nil` when no installer disk is there.
    package var guestAgentInstallerAwaits: Set<GuestAgentScope>? {
        (configuration.removableMedia ?? []).first { isGuestAgentInstaller($0) }?.awaitedAgentScopes
    }

    /// Whether `item` is a guest-agent installer disk on this VM
    /// (``RemovableMediaItem/isInstaller(of:in:)``).
    package func isGuestAgentInstaller(_ item: RemovableMediaItem) -> Bool {
        item.isInstaller(of: bundleProducts.guestAgents, in: bundleLayout)
    }

    package var serialLogURL: URL { bundleLayout.serialLogURL }

    /// Whether the bundle holds a suspend slot.
    package var hasSaveFile: Bool { bundleLayout.hasSaveFile }

    /// The Kernova build that wrote the suspend slot, `nil` when the bundle
    /// holds none or it predates the record.
    package var savedStateVersion: String? { bundleLayout.savedStateVersion }

    /// The Kernova build that wrote snapshot `id`'s saved state, `nil` for a
    /// cold snapshot or one that predates the record.
    package func savedStateVersion(ofSnapshot id: UUID) -> String? {
        bundleLayout.snapshotLayout(id: id).savedStateVersion
    }

    // MARK: - Machine Identity

    /// The machine identifier this VM boots with, `nil` while it has none.
    package var machineIdentity: MachineIdentity? {
        switch configuration.guestOS {
        case .macOS: configuration.machineIdentifierData.map(MachineIdentity.mac)
        case .linux: configuration.genericMachineIdentifierData.map(MachineIdentity.generic)
        }
    }

    // MARK: - Runtime Removable Media

    /// USB mass storage devices currently attached on the XHCI controller.
    ///
    /// One entry per item in `configuration.removableMedia` while the VM is
    /// running; cleared on stop/teardown.
    var liveRemovableMedia: [RemovableMediaDeviceInfo] { sessionContext?.liveRemovableMedia ?? [] }

    /// Records a device that was just attached, live, on the session
    /// `sessionID` names.
    ///
    /// Dropped and logged, rather than asserting, once that session is no
    /// longer the live one — see ``VMActivity/liveSessionID``:
    /// `VMLibrary.runRemovableMediaReconciliation` awaits the framework
    /// attach call, and a power-off (or a power-off and restart) landing on
    /// main during that suspension resolves the continuation against a VM this
    /// record no longer describes — the same race its own
    /// `RemovableMediaDeviceError.noVirtualMachine` handling already treats as a normal
    /// bail, not a programming error.
    func recordAttachedMedia(_ info: RemovableMediaDeviceInfo, for sessionID: UUID) {
        guard let context = sessionWriteTarget(for: sessionID, deviceID: info.id, "attached-media record")
        else { return }
        context.liveRemovableMedia.append(info)
    }

    /// Removes a device's tracking entry and releases the security-scoped
    /// access grant backing it, in that order.
    ///
    /// A no-op, logged, when `sessionID` no longer names the live session — see
    /// ``recordAttachedMedia(_:for:)``. Nothing is released in that case: the
    /// grant this would have dropped belongs to whichever session is live now.
    func forgetAttachedMedia(deviceID: UUID, for sessionID: UUID) {
        guard let context = sessionWriteTarget(for: sessionID, deviceID: deviceID, "detached-media record")
        else { return }
        context.liveRemovableMedia.removeAll { $0.id == deviceID }
        context.fileAccess.releaseAttachmentScope(id: deviceID)
    }

    /// Registers the security-scoped access grant backing a hot-attached
    /// device with the session `sessionID` names, so it is released at detach
    /// or teardown instead of the caller's local scope.
    ///
    /// When that session is no longer the live one, `scope` is released here
    /// directly — see ``recordAttachedMedia(_:for:)`` — rather than left for
    /// the caller's local `deinit`, since `ScopedAccess.release()` is
    /// idempotent.
    func retainMediaScope(_ scope: ScopedAccess, deviceID: UUID, for sessionID: UUID) {
        guard let context = sessionWriteTarget(for: sessionID, deviceID: deviceID, "media scope") else {
            scope.release()
            return
        }
        context.fileAccess.holdAttachmentScope(id: deviceID, scope)
    }

    // MARK: - Runtime USB Accessories

    /// Host USB accessories passed through to this VM's guest, in the order
    /// they were attached — what the library's
    /// ``VMAdmissionPeers/accessoryHolders`` records against this VM.
    package var liveUSBAccessories: [AttachedUSBAccessory] {
        peers?.accessoryHolders.attached(to: self) ?? []
    }

    /// The context a live-session write issued against `sessionID` belongs to,
    /// or `nil` — logged — when that session has been released.
    ///
    /// `deviceID` names the device the write concerns, when it concerns one;
    /// it only shapes the log line.
    private func sessionWriteTarget(
        for sessionID: UUID,
        deviceID: UUID? = nil,
        _ what: StaticString
    ) -> VMSessionContext? {
        guard let sessionContext, liveSessionID == sessionID else {
            let device = deviceID.map { " device \($0)" } ?? ""
            Self.logger.log(
                .notice,
                "Dropping \(what, privacy: .public) for '\(self.name, privacy: .public)'\(device, privacy: .public): session \(sessionID, privacy: .public) is no longer live"
            )
            return nil
        }
        return sessionContext
    }

    // MARK: - Activity

    // Forwarded to ``activity``, which documents each.

    package var lifecycle: VMLifecycle { activity.lifecycle }
    var sessionContext: VMSessionContext? { activity.sessionContext }
    package var session: (any VMSessionOperating)? { activity.session }
    package var liveSessionID: UUID? { activity.liveSessionID }
    package var hasLiveVirtualMachine: Bool { activity.hasLiveVirtualMachine }
    var holdsLiveIdentity: Bool { activity.holdsLiveIdentity }
    package var heldByAnotherCopy: Bool { activity.heldByAnotherCopy }
    var isAtRest: Bool { activity.isAtRest }

    /// Whether this VM claims its machine identity, its MAC address and the
    /// disk images it opens (``claimedDiskImages``) right now: live in this
    /// copy (``holdsLiveIdentity``), a bring-up in flight included, or held by
    /// another copy of Kernova, which may be running it.
    var claimsIdentity: Bool { holdsLiveIdentity || heldByAnotherCopy }

    /// The external disk images this VM has open while it
    /// ``claimsIdentity``, and none otherwise: each its configuration lists,
    /// and each its live session still has attached that the configuration
    /// no longer lists that way — a detach still in flight holds the file.
    ///
    /// A guest-agent installer entry claims nothing: each VM is attached its
    /// own copy of the disk (``GuestAgentDiskCopies``).
    var claimedDiskImages: [DiskImageClaim] {
        guard claimsIdentity else { return [] }
        let agents = bundleProducts.guestAgents
        let access = sessionContext?.fileAccess
        func claim(id: UUID, path: String, readOnly: Bool) -> DiskImageClaim {
            DiskImageClaim(
                identities: ExternalFileReference.fileIdentities(
                    forPath: path, resolvedTarget: access?.resolvedPath(of: id)),
                writable: !readOnly)
        }
        let listed = configuration.externalFileReferences.filter(\.kind.isDiskImage)
        var claims = listed.filter { !agents.isInstallerDisk(path: $0.path) }.map {
            claim(id: $0.id, path: $0.path, readOnly: $0.readOnly)
        }
        for live in liveRemovableMedia where !agents.isInstallerDisk(path: live.path) {
            let listedAsLive = listed.contains {
                $0.id == live.id && $0.path == live.path && $0.readOnly == live.readOnly
            }
            guard !listedAsLive else { continue }
            claims.append(claim(id: live.id, path: live.path, readOnly: live.readOnly))
        }
        return claims
    }
    package var isKeepingAppAlive: Bool { activity.isKeepingAppAlive }
    package var hasActiveDisplay: Bool { activity.hasActiveDisplay }

    /// How the user ends this VM's process, which Kernova waits on and cannot
    /// end itself, while a stop of its live session is pending
    /// (``VMActivity/liveSessionIsStopping``) — a Force Stop, a revert's
    /// teardown, the installer's VM — and `nil` otherwise.
    package var processEndInstruction: VMProcessEndInstruction? {
        guard activity.liveSessionIsStopping else { return nil }
        return VMProcessEndInstruction(
            appName: bundleProducts.displayName, bundlePath: bundleURL.path(percentEncoded: false))
    }

    package func adoptBuildProducts(
        _ attempt: borrowing VMSessionAttempt, _ products: VMSessionBuildProducts
    ) {
        activity.adoptBuildProducts(attempt, products)
    }

    package func makeSessionEvents() -> VMSessionEvents {
        activity.makeSessionEvents()
    }

    /// Binds `session` to the bring-up holding this VM through `attempt`
    /// (``VMActivity/beginSession(_:_:)``), answering the context that now
    /// holds it.
    package func beginSession(
        _ attempt: consuming VMSessionAttempt, _ session: any VMSessionOperating
    ) -> VMSessionContext {
        activity.beginSession(attempt, session)
    }

    // MARK: - Admission Facts

    /// What the library contributes to this VM's admission — wired by
    /// `VMLibrary.wireHooks(for:)`. An instance outside a library has no
    /// peers, so no peer fact refuses its admission, and it can reserve no
    /// USB accessory.
    @ObservationIgnored weak var peers: (any VMAdmissionPeers)?

    var admissionFacts: VMAdmission.Facts {
        VMAdmission.Facts(
            hasSaveFile: hasSaveFile,
            hasSnapshots: !snapshotManifest.isEmpty,
            guestOS: configuration.guestOS,
            networkEnabled: configuration.networkEnabled,
            savedStateSurvivesMembershipMove: configuration.savedStateSurvivesMembershipMove,
            reachesGuestAgent: reachesGuestAgent,
            hasPendingGuestSetup: configuration.pendingGuestSetup != nil,
            usbPassthroughGap: peers?.usbPassthroughGap,
            writesOutsideBundle: configuration.writesOutsideBundle,
            identityConflict: nil,
            accessoryHolder: nil,
            terminating: peers?.isTerminating ?? false,
            heldByAnotherCopy: heldByAnotherCopy)
    }

    /// The VM claiming the identity (``claimsIdentity``) that bringing this
    /// one up by `kind` would duplicate, or `nil` when nothing collides or
    /// `override` waives the collision.
    func identityConflict(
        for kind: VMBringUpKind, override: VMIdentityOverride
    ) -> VMIdentityConflict? {
        peers?.identityConflict(
            for: self, bringingUp: configuration(broughtUpBy: kind), override: override)
    }

    /// The first symbolic link anywhere in this VM's bundle, read from disk
    /// now (``VMBundleItems/symbolicLink(below:)``), or `nil` when it holds
    /// none. VZ would open a linked disk through the link, writing the guest
    /// into whatever file it points at.
    var bundleSymbolicLink: VMBundleItems.SymbolicLinkError? {
        VMBundleItems.symbolicLink(below: bundleURL)
    }

    /// Whether this VM and `other` claim the same ``machineIdentity``. A VM
    /// with no identifier shares it with no one.
    func sharesMachineIdentity(with other: VMInstance) -> Bool {
        machineIdentity != nil && machineIdentity == other.machineIdentity
    }

    /// The configuration `kind` puts in front of VZ, as far as identity reads
    /// it — network device and disk images: this VM's own, except for a
    /// revert, which lands what the snapshot was captured with
    /// (``VMSnapshot/installed(on:)``), read when the manifest was.
    func configuration(broughtUpBy kind: VMBringUpKind) -> VMConfiguration {
        guard case .reverting(let snapshotID, _) = kind,
            let snapshot = snapshotManifest.snapshot(id: snapshotID)
        else { return configuration }
        return snapshot.installed(on: configuration)
    }

    /// `true` when the bundle holds a saved state and nothing is live — the VM
    /// a Resume restores and a Discard Saved State empties, wherever it
    /// rests.
    ///
    /// The file rather than the rest, because the two can disagree: a
    /// bring-up that gives up before the restore leaves the slot exactly as it
    /// found it, however that failure was classified.
    var holdsSuspendedSession: Bool { isAtRest && hasSaveFile }

    /// How Take Snapshot would capture right now, or `nil` when the VM refuses
    /// it — the capability's own request and decision.
    package var snapshotCaptureMode: VMCaptureMode? {
        guard let request = VMCapability.takeSnapshot.request(on: self),
            case .operation(.capturingSnapshot(let mode)) = request,
            activity.decide(request, posture: .offer) == .admit
        else { return nil }
        return mode
    }

    // MARK: - Wire Projection

    /// This VM as any refusal or listing names it.
    var summary: VMSummary {
        VMSummary(id: instanceID, name: name, state: stateReport)
    }

    // MARK: - Ephemeral Mode

    /// The snapshot the end of a session returns this VM to, or `nil` when
    /// Ephemeral Mode is off or names a snapshot the manifest no longer lists.
    ///
    /// The one read every ephemeral path gates on, so a mode left on with a
    /// baseline that has gone reverts nothing rather than failing as a session
    /// ends.
    package var ephemeralBaselineSnapshot: VMSnapshot? {
        guard hostState.ephemeralModeEnabled,
            let id = hostState.ephemeralBaselineSnapshotID
        else { return nil }
        return snapshotManifest.snapshot(id: id)
    }

    /// Whether the last read of the bundle refused the `config.json` of the
    /// snapshot the end of a session returns this VM to — a revert to it fails
    /// before it changes anything, so the session's changes would stay on the
    /// disks.
    var ephemeralBaselineIsUnreadable: Bool {
        guard let baseline = ephemeralBaselineSnapshot else { return false }
        return unreadableFiles.contains { $0.snapshotID == baseline.id }
    }

    /// `true` while a session this VM's baseline will discard is in memory —
    /// what the running Ephemeral marker reports.
    package var hasLiveEphemeralSession: Bool {
        ephemeralBaselineSnapshot != nil && hasLiveVirtualMachine
    }

    /// `true` when this VM is resting on its Ephemeral baseline's own saved
    /// state — the state a revert produces, so reverting again changes nothing.
    ///
    /// Read as a computed value rather than tracked: the bundle's suspend slot
    /// only changes as the VM's lifecycle moves — a suspend writes it, a
    /// discard removes it, a revert clones the baseline's in — so an observer
    /// tracking `lifecycle` through the guard below re-reads this at every
    /// moment it can differ.
    package var isRestingAtEphemeralBaseline: Bool {
        guard holdsSuspendedSession, let baseline = ephemeralBaselineSnapshot else { return false }
        return bundleLayout.saveFileIsCopyOfSnapshot(id: baseline.id)
    }

    /// The snapshot turning Ephemeral Mode on pins as the baseline — the
    /// answer the `ephemeral` key writes — `nil` while the mode is on, or
    /// with no snapshot to pin.
    package var ephemeralEnableBaseline: VMSnapshot? {
        guard !hostState.ephemeralModeEnabled,
            let id = snapshotManifest.defaultEphemeralBaseline(
                preferring: hostState.ephemeralBaselineSnapshotID)
        else { return nil }
        return snapshotManifest.snapshot(id: id)
    }

    /// What the stop verb does to the saved state this VM holds, `nil` when
    /// it holds none — the one answer the stop and every judgment of where it
    /// leaves the VM read.
    var savedStateDiscard: VMSavedStateDiscard? {
        guard holdsSuspendedSession else { return nil }
        return ephemeralBaselineSnapshot.map { .revertsToBaseline($0) } ?? .deletesSaveFile
    }

    /// `true` when `snapshot` is pinned as this VM's Ephemeral baseline, which
    /// the snapshot delete refuses until the mode is off.
    package func isEphemeralBaseline(_ snapshot: VMSnapshot) -> Bool {
        ephemeralBaselineSnapshot?.id == snapshot.id
    }

    package var isInFullscreen: Bool { displayMode == .fullscreen }

    /// `true` when the display is not hosted inline — pop-out, fullscreen, or
    /// closed-while-headless (`.hidden`), all of which offer "Pop In".
    package var isDisplayDetached: Bool { displayMode != .inline }

    // MARK: - Session Lifecycle

    /// Opens the context one boot attempt's session state lives in — one
    /// that cold-boots a guest running no Kernova agent when
    /// `bootedWithoutAgents` (``VMSessionContext/bootedWithoutAgents``) — and
    /// takes the security scopes its configuration build needs, answering the
    /// attempt its build fills and its session binds through.
    ///
    /// Called at the top of every bring-up — including an install-time build,
    /// where a pre-install VM can already carry bookmarked external attachments
    /// from settings. The two are one call because a scope with no context to
    /// hold it is a leak, and a context with no scopes cannot build.
    package func beginSessionContext(
        _ bringUp: borrowing VMBringUpContext, bootedWithoutAgents: Bool
    ) -> VMSessionAttempt {
        let attempt = activity.beginSessionContext(bringUp) {
            makeSessionContext(bootedWithoutAgents: bootedWithoutAgents)
        }
        writeHeals(of: attempt.context, bringUp.operation.permit)
        return attempt
    }

    /// The configuration a cold boot builds: this VM's under the current
    /// device policy, which is recorded in the bundle first so a state saved
    /// from the session restores into the devices it was built with.
    ///
    /// Throws what kept the record from landing, so no session runs in a
    /// shape the bundle does not record.
    package func coldBootConfiguration(_ bringUp: borrowing VMBringUpContext) throws -> VMConfiguration {
        let agents = bundleProducts.guestAgents
        let layout = bundleLayout
        if configuration.deviceShape != .current || hasGuestAgentInstallerMounted {
            try bringUp.operation.permit.updateConfiguration {
                $0.deviceShape = .current
                // The disk was the last session's; this one starts without it.
                $0.removeInstallerDisks(of: agents, in: layout)
            }.get()
        }
        // Each boot that attaches an installer disk makes its own copy.
        GuestAgentDiskCopies.removeAll(in: bundleLayout)
        return effectiveConfiguration
    }

    #if DEBUG
    /// ``beginSessionContext(_:bootedWithoutAgents:)`` for a guest that runs
    /// its agents, with no bring-up behind it, replacing and releasing any
    /// prior context; tests only.
    @discardableResult
    func beginSessionContextForTesting() -> VMSessionContext {
        activity.installSessionContextForTesting {
            makeSessionContext(bootedWithoutAgents: false)
        }
    }
    #endif

    private func makeSessionContext(bootedWithoutAgents: Bool) -> VMSessionContext {
        let context = VMSessionContext(bootedWithoutAgents: bootedWithoutAgents, agentHub: agentHub)
        openRuntimeFileAccess(into: context)
        return context
    }

    // MARK: - Activity Callbacks

    /// Called by ``activity`` once the session `ended` is released: a run
    /// that settled running records its end, and every run commits the agents
    /// it saw (``commitAgentSightings(of:runEnded:osVersion:)``).
    func sessionDidEnd(_ ended: VMSessionContext) {
        if ended.runningSince != nil { recordLastRun(at: Date()) }
        commitAgentSightings(of: ended, runEnded: true)
    }

    /// Called by ``activity`` when a session's guest becomes paused or stops
    /// being paused (``VMLifecycle/guestIsPaused``), whoever paused it — a
    /// pause, host sleep, a suspend, a live snapshot or clone: a paused guest
    /// cannot run its agents, so their silence is not judged.
    func guestPauseDidChange(_ isPaused: Bool) {
        agentHub.setGuestFrozen(isPaused)
    }

    /// Called by ``activity`` on every edge where a session's guest begins to
    /// run (``VMLifecycle/guestRuns``) — its first execution, each resume, a
    /// stop that clears with the session still live — so attachment recovery
    /// reconciles whatever moved while it could not.
    func guestBeganRunning() {
        networkAttachmentCoordinator?.activate()
    }

    /// Called by ``activity`` once a power-off has rested the VM, before the
    /// session's end is settled.
    func guestDidPowerOff() {
        // Reset so the next start lands on the display rather than inheriting
        // a stuck settings mode from the previous session.
        detailPaneMode = .display
        onGuestPoweredOff?()
    }

    /// Called by ``activity`` once an operation has ended with the session
    /// settled running.
    func sessionDidSettleRunning() {
        guard let sessionContext, sessionContext.runningSince == nil else { return }
        let now = Date()
        sessionContext.runningSince = now
        recordLastRun(at: now)
    }

    // MARK: - Serial Console I/O

    /// Begins reading from the serial output pipe.
    ///
    /// Output is written to the on-disk `serial.log` (size-capped by
    /// `SerialLogWriter`) and tee'd to the `SerialSocketRelay` when enabled.
    package func startSerialReading() {
        guard let context = sessionContext, let outputPipe = context.serialOutputPipe else {
            return
        }

        // Created once per session so the readability handler can capture them
        // as `Sendable` locals — the handler must never touch `self` off-actor.
        let writer = SerialLogWriter(bundleAt: bundleURL, fileNumber: bundle.identity?.fileNumber, label: name)
        context.serialLogWriter = writer
        let relay = makeSerialRelay(in: context)

        outputPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }

            writer.write(data)
            relay?.forwardOutput(data)
        }

        Self.logger.log(.info, "Serial reading started for '\(self.name, privacy: .public)'")
    }

    /// Creates the per-session serial relay and, when enabled, starts it.
    ///
    /// Also stores it on `context`; returns `nil` when the input pipe is missing.
    private func makeSerialRelay(in context: VMSessionContext) -> SerialSocketRelay? {
        guard let inputPipe = context.serialInputPipe else { return nil }
        let relay = SerialSocketRelay(
            path: Self.serialSocketPath(for: instanceID),
            guestInputWriteHandle: inputPipe.fileHandleForWriting,
            label: name
        )
        context.serialSocketRelay = relay
        if configuration.serialSocketRelayEnabled {
            relay.start()
        }
        return relay
    }

    /// On-disk path for a VM's serial relay socket.
    ///
    /// Short filename under the temporary directory: the VM bundle path exceeds
    /// the 104-byte cap on `sockaddr_un.sun_path`. 16 hex digits of the UUID
    /// keep two VMs from colliding while staying within it.
    package static func serialSocketPath(for id: UUID) -> String {
        let short = id.uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
        return (NSTemporaryDirectory() as NSString).appendingPathComponent("knv-\(short).sock")
    }

    // MARK: - Clipboard

    /// When `configuration` has the Mac's clipboard offered to the guest: at
    /// every copy while passthrough is effective, and otherwise only by the
    /// clipboard commands. The guest agent hears the same setting in
    /// CLIPBOARD's policy (``agentHubPolicy(for:maxPasteBytes:followedBackingScale:)``).
    static func clipboardOfferGate(for configuration: VMConfiguration) -> ClipboardOfferGate {
        configuration.clipboardPassthroughIsEffective ? .everyCopy : .onCommand
    }

    /// Copy Guest Clipboard to Mac: asks the guest to offer its clipboard as
    /// it stands now.
    package func copyGuestClipboardToMac() {
        hubClipboard.end.requestOffer()
    }

    /// Copy Mac Clipboard to Guest: offers the Mac's clipboard as it stands
    /// now.
    package func copyMacClipboardToGuest() {
        hubClipboard.end.offerOnCommand()
    }

    /// Dismisses `refusal`, the one a surface rendered, while it still stands
    /// (``ClipboardTransferReporter/dismiss(_:)``).
    package func dismissClipboardRefusal(_ refusal: ClipboardTransferRefusal) {
        clipboardTransfers.dismiss(refusal)
    }

    // MARK: - Agent Transport Lifecycle

    /// Attaches the agent hub's transport on the live session's
    /// `VZVirtioSocketDevice` (``attachAgentTransport(_:)``); a no-op when the
    /// session has none. A transport attached before is detached first.
    package func attachSessionAgentTransport() {
        guard let transport = session?.makeAgentTransport() else { return }
        attachAgentTransport(transport)
    }

    /// Attaches `transport` to the hub for this session, with the policy and
    /// log label current now, under the session's tag.
    func attachAgentTransport(_ transport: any GuestStreamTransport) {
        guard let context = sessionContext else { return }
        agentHub.attach(
            transport, policy: agentHubPolicy(for: configuration),
            republisher: GuestLogRepublisher(vmLabel: name), tag: context.agentAttachment)
        context.hasAgentTransport = true
    }

    // MARK: - Display Scale

    /// The session's display is sized to a view whose backing scale factor is
    /// `backingScale`: the agents are told the scale that follows from it.
    package func displayFollowsView(at backingScale: CGFloat) {
        guard let sessionContext, sessionContext.followedBackingScale != backingScale else { return }
        sessionContext.followedBackingScale = backingScale
        resendAgentPolicy()
    }

    // MARK: - Agent Policy

    /// The paste ceiling may have risen: the guest's clipboard a lower one cut
    /// is written to the Mac again while it still stands there.
    func clipboardPasteCeilingChanged() {
        hubClipboard.pasteCeilingChanged()
    }

    /// Re-pushes the current policy to the guest agents.
    ///
    /// For app-wide settings that reach the guest but produce no `VMConfiguration`
    /// diff for `applyLivePolicy` to notice, and for what the session's display
    /// follows. A later session derives its own as it attaches
    /// (``attachAgentTransport(_:)``).
    func resendAgentPolicy() {
        agentHub.setPolicy(agentHubPolicy(for: configuration))
    }

    // MARK: - Observations

    /// Records `date` as the last moment this VM was running
    /// (``VMHostState/lastRunAt``).
    private func recordLastRun(at date: Date) {
        recordObservation("the last run") { permit in
            _ = permit.updateSettings(configuration: { _ in }, hostState: { $0.lastRunAt = date })
        }
    }

    /// Writes what the host observed of the guest under an
    /// ``VMEditClasses/observations`` permit. A VM whose state admits none
    /// keeps the observation in its session only, and the next one that
    /// differs from the committed record writes again.
    private func recordObservation(
        _ what: StaticString, _ write: (borrowing VMEditPermit) -> Void
    ) {
        do {
            try activity.edit(.observations, write)
        } catch {
            Self.logger.log(
                .notice,
                "Did not record \(String(describing: what), privacy: .public) for '\(self.name, privacy: .public)': \(String(describing: error), privacy: .public)"
            )
        }
    }

    /// Reacts to a configuration change: pushes the agent hub its new policy
    /// and the clipboard its gate, and applies what a running VM takes live.
    ///
    /// The policy pushed here is the current session's: a later one derives its
    /// own as it attaches (``attachAgentTransport(_:)``).
    func applyLivePolicy(oldConfig: VMConfiguration, newConfig: VMConfiguration) {
        if agentHubPolicy(for: oldConfig) != agentHubPolicy(for: newConfig) {
            agentHub.setPolicy(agentHubPolicy(for: newConfig))
        }
        hubClipboard.setGate(Self.clipboardOfferGate(for: newConfig))

        guard hasLiveVirtualMachine else { return }

        // The coordinator exists exactly while the session has a network
        // device, and acts only while it is eligible.
        if oldConfig.networkChoice != newConfig.networkChoice {
            networkAttachmentCoordinator?.configurationChanged()
        }

        if oldConfig.serialSocketRelayEnabled != newConfig.serialSocketRelayEnabled {
            applyLiveSerialRelayPolicy(enabled: newConfig.serialSocketRelayEnabled)
        }
    }

    /// Starts or stops the host-side serial relay live.
    ///
    /// Flips the socket on the session's existing relay object — the output
    /// readability handler already holds a reference to it.
    private func applyLiveSerialRelayPolicy(enabled: Bool) {
        if enabled {
            sessionContext?.serialSocketRelay?.start()
        } else {
            sessionContext?.serialSocketRelay?.stop()
        }
        Self.logger.log(
            .notice,
            "Serial relay \(enabled ? "enabled" : "disabled", privacy: .public) live for '\(self.name, privacy: .public)'"
        )
    }
}

/// What discarding a VM's saved state does, and where it leaves the VM.
enum VMSavedStateDiscard: Equatable {
    /// Deletes the save file, leaving the VM stopped on its disks as they are.
    case deletesSaveFile
    /// Reverts the VM to its Ephemeral Mode baseline, which lands it as the
    /// baseline holds it: the session's changes to its disks go too.
    case revertsToBaseline(VMSnapshot)

    /// Where the VM rests once the discard lands, and whether it holds a saved
    /// state there — a warm baseline's own.
    var landing: (rest: VMLifecycle.Rest, holdsSaveFile: Bool) {
        switch self {
        case .deletesSaveFile: (.stopped, false)
        case .revertsToBaseline(let baseline):
            baseline.kind == .warm ? (.suspended, true) : (.stopped, false)
        }
    }
}

/// Where the agent hub's snapshots land: the instance, once it exists, which
/// its hub is built before.
@MainActor
private final class AgentHubSnapshotRelay {
    weak var instance: VMInstance?
}
