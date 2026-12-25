import Foundation
import KernovaAgentHost
import KernovaCommandModel
import KernovaLogging
import KernovaPasteboard

/// The set of VMs the app knows about, the arrivals becoming ones, and the
/// bookkeeping that keeps them in step with the bundles on disk: membership
/// and manual ordering, the one ``adopt(_:publishing:into:)`` every bundle
/// enters the library through, the policy every write of a VM's settings and
/// pairings passes on its way to that VM's ``VMBundle``. The library read, the directory-watched
/// reconcile and the arrival pipeline live in `VMLibrary+Membership.swift`.
///
/// It also sequences the collaborators it owns — ``macAddresses``,
/// ``removableMedia`` and ``guestAddresses`` — because only the library knows
/// where in a configuration write each of them belongs.
///
/// Headless: it imports no AppKit and holds no presenter. Anything a user has
/// to be told about leaves through ``onFailure`` or ``onNotice``, and the
/// `VMInstance` hooks
/// whose handling belongs elsewhere — ``onCurrentAgentsArrived``,
/// ``onUnsettledSession`` and ``onSessionStarted`` —
/// leave through their own closures.
/// ``VMLibraryViewModel`` is the AppKit adapter that owns one of these and
/// wires them all.
@MainActor
@Observable
package final class VMLibrary: VMAdmissionPeers {
    /// What the library's own records go to.
    let logger = KernovaLogger(subsystem: "app.kernova", category: "VMLibrary")

    // MARK: - Services

    let storageService: any VMStorageProviding
    /// What every VM's bundle is built by, over ``configurationPolicy``.
    let bundleFactory: VMBundle.Factory
    /// What every configuration commit to one of this library's bundles
    /// answers to.
    let configurationPolicy: VMLibraryConfigurationPolicy
    let lifecycle: VMLifecycleCoordinator

    /// Where each VM's answer for the account it owes its guest is held — the
    /// half of that account no bundle carries. Keyed by identifier, so a
    /// create's answer is held for its arrival and stays with the VM it becomes.
    private let guestAccountPasswords: any GuestAccountPasswordStoring

    let preferences: AppPreferences

    /// What this build's signature authorizes, as every surface that degrades
    /// without an entitlement reads it.
    let entitlements: EntitlementService

    /// What Virtualization answers about this Mac — the resources a guest may
    /// be given, fresh machine identities, its verdict on a guest account.
    package let virtualizationHost: any VirtualizationHostProviding

    /// The named networks VMs join together.
    let networks: VMNetworkDirectory

    /// The host interfaces a network naming one is titled from.
    @ObservationIgnored package let bridgedInterfaces: any BridgedInterfaceProviding
    /// The library's smart groups, folders and tags.
    package let organization: VMOrganizationDirectory

    // MARK: - Collaborators

    /// Drives a running VM's XHCI removable-media list to what its
    /// configuration asks for, dispatched from
    /// ``VMLibraryConfigurationPolicy/committed(on:from:to:)``.
    @ObservationIgnored let removableMedia: VMRemovableMediaReconciler

    /// The uniqueness of each VM's MAC address across the library.
    @ObservationIgnored let macAddresses: VMMACAddressRegistry

    /// Which identity another live VM already claims, for the refusal every
    /// bring-up passes.
    @ObservationIgnored let liveIdentities: VMLiveIdentities

    /// The address each running VM's guest is seen using on its network.
    @ObservationIgnored let guestAddresses: GuestAddressObserver

    /// Which VM holds each USB accessory passed through to a guest.
    @ObservationIgnored let accessoryHolders = VMAccessoryHolders()

    // MARK: - Adapter Hooks

    /// Receives every failure of an action the library took that a user
    /// needs to see: the error, the action it ended, and what it is about.
    ///
    /// The library presents nothing itself; the adapter routes these to its
    /// presenter, as it routes every other failure.
    @ObservationIgnored var onFailure: ((_ error: any Error, _ action: FailedAction, _ subject: AlertSubject) -> Void)?

    /// Receives everything else the library needs a user to see — something
    /// that happened rather than an action of its own that failed — headed
    /// `title`.
    @ObservationIgnored var onNotice: ((_ title: String, _ message: String, _ subject: AlertSubject) -> Void)?

    /// Fires with the scopes of a VM's guest agents that just connected
    /// current, for what the installer disk waits for.
    @ObservationIgnored var onCurrentAgentsArrived: ((VMInstance, Set<GuestAgentScope>) -> Void)?

    /// Fires once a power-off has rested a VM, for the installer disk's removal.
    @ObservationIgnored var onGuestPoweredOff: ((VMInstance) -> Void)?

    /// Fires when a VM's session is found to have ended with its changes
    /// unsettled, answering the baseline revert an Ephemeral Mode VM owes.
    @ObservationIgnored var onUnsettledSession: ((VMInstance) -> [VMFollowUp])?

    /// Fires when an arrival settles as no VM, in the same main-actor step as
    /// — and just before — its row leaves the library.
    @ObservationIgnored var onArrivalFailed: ((VMArrival, any Error) -> Void)?

    /// Fires once per session of a VM, as its guest first executes, answering
    /// the attaches of the accessories paired with it.
    @ObservationIgnored var onSessionStarted: ((VMInstance) -> [VMFollowUp])?

    /// Fires when a read of the library finds a config file it cannot read
    /// that no earlier read reported — the cue to put the config check in
    /// front of the user.
    @ObservationIgnored var onUnreadableFilesFound: (() -> Void)?

    // MARK: - Capabilities

    /// Every per-VM capability predicate, derived from this library — what a
    /// verb's own guard asks and what each surface enables its controls from.
    var capabilities: VMCapabilityCatalog { VMCapabilityCatalog(library: self) }

    // MARK: - State

    /// Every row of the library in manual order, each identifier at most
    /// once: the VMs, and the arrivals becoming ones.
    ///
    /// Written only in this file, where ``adopt(_:publishing:into:)`` is the
    /// one path a `.vm` entry enters by. Every change gives the names out
    /// again (``reassignNames()``), so no entry is listed under a name another
    /// goes by; a change of many entries — a load, a reconcile — is made to a
    /// copy and set once (``changeEntries(_:)``).
    package private(set) var entries: [LibraryEntry] = [] {
        didSet { reassignNames() }
    }

    /// Makes `change` to the entries as one change: `change` works on a copy,
    /// which then replaces ``entries`` whole.
    ///
    /// `change` reads the entries only through its argument: ``entries``,
    /// ``instances`` and ``arrivals`` read what was there before it.
    func changeEntries<Result>(_ change: (inout [LibraryEntry]) throws -> Result) rethrows -> Result {
        var changed = entries
        let result = try change(&changed)
        entries = changed
        return result
    }

    /// The VMs, in manual order.
    package var instances: [VMInstance] { entries.compactMap(\.vm) }

    /// The creates, clones and imports still writing their bundles.
    var arrivals: [VMArrival] { entries.compactMap(\.arrival) }

    #if DEBUG
    /// Adds the VM `read` describes to the library as it stands, unwired — a
    /// test's stand-in for a VM a load would have adopted, its bundle built by
    /// ``bundleFactory`` as every VM's is, and its agent hub's connections by
    /// `agentConnector` when one is given.
    @discardableResult
    func admitForTesting(
        _ read: VMBundleRead, placedAt placement: VMLifecycle, preferences: AppPreferences,
        agentConnector: (any HostConnectionMaking)? = nil
    ) -> VMInstance {
        let instance = VMInstance(
            bundle: bundleFactory.make(read, identity: storageService.bundleIdentity(at: read.files.url)),
            rest: .stopped, preferences: preferences, hostPasteboard: hostPasteboard,
            bundleProducts: bundleProducts, agentConnector: agentConnector)
        if placement != VMLifecycle(rest: .stopped) { instance.activity.placeForTesting(placement) }
        entries.append(.vm(instance))
        return instance
    }
    #endif

    /// Whether the library's first listing of the VMs directory is taken:
    /// every bundle it listed has a row, a VM's or one whose read is still
    /// under way (``PendingBundle``).
    ///
    /// `false` until then, so UI can tell "no VMs" from "not listed yet".
    /// Stays `true` across later reloads, and is set even when the listing
    /// fails: the answer is then known to be empty.
    var hasLoadedLibrary = false

    /// The selected sidebar row, whose entry is ``selectedID``.
    ///
    /// The sidebar writes the row the user picks. Everything else selects
    /// through ``selectRevealing(_:in:)``, which first makes the entry listed.
    var selection: SidebarRowKey? {
        didSet {
            if selectedLibraryEntryID != retainedEntryID {
                retainedEntryID = selectedLibraryEntryID.flatMap { sidebarNarrowingAdmits($0) ? $0 : nil }
            }
            if selection?.section != oldValue?.section || selection?.entryID != oldValue?.entryID {
                isRevealPending = false
            }
            if selection != oldValue { preferences.sidebarSelection = selection }
        }
    }

    /// The entry selected in the library section that the section keeps
    /// listing once a change to its own values — a status, a network, its
    /// name — stops the filter or the search admitting it, as Mail keeps a
    /// selected message the filter no longer matches.
    ///
    /// Follows the selection onto any library row the filter and the search
    /// admit, so it lapses as soon as the selection moves off the row — into a
    /// smart group included; a filter or search edit drops it before it
    /// re-applies, so an edit still hides the VM and clears the selection.
    private(set) var retainedEntryID: UUID?

    /// The selected entry when its row is in the library section, the one
    /// section that retains.
    private var selectedLibraryEntryID: UUID? {
        selection?.section == .library ? selection?.entryID : nil
    }

    /// Whether the sidebar still owes the selected row a reveal: opening the
    /// collapsed sections that hide it.
    ///
    /// Set by ``selectRevealing(_:in:)`` and ``selectArrival(_:in:)``, and held
    /// until the sidebar takes it (``takePendingReveal()``) — however long
    /// before the sidebar exists that is. It belongs to the selected entry in
    /// its section: a grouping moving that row under another header keeps it,
    /// and a selection of any other entry or section drops it, so a reveal
    /// never outlives the selection it was made for, and a restored or clicked
    /// selection opens nothing.
    private(set) var isRevealPending = false

    /// Whether the selected row was owed a reveal, which is then no longer
    /// owed.
    func takePendingReveal() -> Bool {
        defer { isRevealPending = false }
        return isRevealPending
    }

    private func sidebarNarrowingAdmits(_ id: UUID) -> Bool {
        guard let entry = entries.first(where: { $0.id == id }) else { return false }
        return sidebarSearch.admits(entry.name)
            && (sidebarContext.subject(of: entry).map(sidebarOptions.filter.admits) ?? true)
    }

    /// The selected entry's identifier.
    ///
    /// Setting a different entry selects its library row; setting the entry
    /// already selected leaves the row it is selected in. Set only here, so
    /// nothing outside the library selects an entry the sidebar hides.
    private(set) var selectedID: UUID? {
        get { selection?.entryID }
        set {
            guard newValue != selection?.entryID else { return }
            selection = newValue.map(SidebarRowKey.library)
        }
    }

    /// How the sidebar narrows, orders and groups the library, read from
    /// ``AppPreferences/sidebarViewOptions`` at init and written back on every
    /// change — whether or not a library window is open.
    ///
    /// Beside ``selection`` because every rule that moves the selection reads
    /// what the sidebar shows: a filter edit that hides the selected VM clears
    /// the selection, and a sort, grouping or details edit keeps it.
    package var sidebarOptions: SidebarViewOptions {
        didSet {
            guard sidebarOptions != oldValue else { return }
            preferences.sidebarViewOptions = sidebarOptions
            guard sidebarOptions.filter != oldValue.filter else {
                reconcileSelection()
                return
            }
            renarrow()
        }
    }

    /// What the sidebar's search field narrows every sidebar section to.
    ///
    /// Held beside ``sidebarOptions`` rather than in it, so nothing that
    /// reads or keeps the options — a saved smart group, Clear Filters — takes
    /// the search along. An edit moves the selection as a filter edit does.
    package var sidebarSearch = SidebarNameSearch() {
        didSet {
            guard sidebarSearch != oldValue else { return }
            renarrow()
        }
    }

    /// Re-applies a changed filter or search: the retained entry drops first,
    /// so the change hides it like any other, and the selection then left in
    /// the library section is the one retained.
    private func renarrow() {
        retainedEntryID = nil
        reconcileSelection()
        retainedEntryID = selectedLibraryEntryID
    }

    /// Fills the search with `term` and selects the VM it most likely names,
    /// by ``SidebarNameSearch/bestMatch(in:name:)`` over the library's order —
    /// what a search from outside the app shows.
    package func showSearchResults(for term: String) {
        sidebarSearch = SidebarNameSearch(text: term)
        if let best = sidebarSearch.bestMatch(in: entries, name: \.name) {
            selectRevealing(best.id)
        }
    }

    /// Makes `edit` to ``sidebarOptions``, leaving the other options as they
    /// stand.
    package func editSidebarOptions(_ edit: SidebarViewOptions.Edit) {
        sidebarOptions = sidebarOptions.applying(edit)
    }

    /// Drops `section` from ``AppPreferences/collapsedSidebarSections``, for a
    /// smart group or folder deleted: no section will list it again.
    func forgetCollapsed(_ section: SidebarSectionID) {
        preferences.collapsedSidebarSections.removeAll { $0 == section.rawValue }
    }

    /// The rows the sidebar shows for the library as it stands.
    ///
    /// Reads every value ``sidebarOptions`` filters, orders or groups by, so
    /// an observation computing it tracks exactly those.
    var sidebarLayout: SidebarLayout { sidebarLayout(options: sidebarOptions, search: sidebarSearch) }

    /// The rows the sidebar would show for the library under `options` and
    /// `search`.
    private func sidebarLayout(options: SidebarViewOptions, search: SidebarNameSearch) -> SidebarLayout {
        .project(
            entries: entries, options: options, search: search, retaining: retainedEntryID,
            organization: organization.state.map(\.sections), context: sidebarContext)
    }

    /// Moves the section `id` identifies — a smart group, a folder or the
    /// library — to just before the one `successor` identifies, or after every
    /// other when `successor` is `nil`.
    package func moveSection(_ id: SidebarSectionID, before successor: SidebarSectionID?) throws {
        try organization.moveSection(id, before: successor)
    }

    /// What the sidebar's projection, its filter menu and every ``VMInfo``
    /// read besides the entries.
    ///
    /// Each context enumerates the host's interfaces at most once, and only
    /// when a VM's network names one: a pass titles every bridged VM from one
    /// enumeration, and the next pass sees the host as it is then.
    var sidebarContext: SidebarLayout.Context {
        let named = networks.state
        let entitlements = entitlements
        let interfaces = HostInterfaceEnumeration(provider: bridgedInterfaces)
        return SidebarLayout.Context(
            bundledPayloadHashes: bundledPayloadHashes, networks: named,
            tags: organization.tags,
            networkTitle: { config in
                NetworkModeChoice.label(
                    of: config, entitlements: entitlements, interfaces: interfaces.interfaces,
                    networks: named
                ).text
            })
    }

    /// Moves ``selection`` onto what `layout` — by default the current
    /// ``sidebarLayout`` — shows, by ``SidebarLayout/reconciled(_:libraryHolds:)``,
    /// and ends a ``sidebarRename`` request it lists nowhere.
    func reconcileSelection(with layout: SidebarLayout? = nil) {
        let layout = layout ?? sidebarLayout
        let reconciled = layout.reconciled(selection) { id in entries.contains { $0.id == id } }
        if reconciled != selection { selection = reconciled }
        if let rename = sidebarRename, !lists(rename, in: layout) { sidebarRename = nil }
    }

    /// Whether `layout` lists what `rename` is open on: a row of the entry,
    /// or the group's section.
    private func lists(_ rename: SidebarRename, in layout: SidebarLayout) -> Bool {
        switch rename {
        case .entry(let id): layout.resolve(preferredRow(of: id)) != nil
        case .group(let kind, let id): layout.sections.contains { $0.id == SidebarSectionID(kind, id) }
        }
    }

    /// What a rename in the sidebar is asked for on: an entry in its row, or
    /// a smart group or folder on its section's header.
    ///
    /// Reconciled with the selection: a layout listing nowhere for it ends the
    /// request, so it never waits for a row to come back and opens a rename
    /// nobody is asking for any more. The text typed into a row or header a
    /// change takes down is committed, as the edit ending commits it.
    var sidebarRename: SidebarRename?

    /// The row the entry `id` is looked for from: its row in `section` when
    /// one is named, else the selected row when it is the entry's, else its
    /// library row — where a reveal starts (``SidebarLayout/revealTarget(_:)``)
    /// and what a sidebar rename resolves (``SidebarLayout/resolve(_:)``).
    package func preferredRow(of id: UUID, in section: SidebarSectionID? = nil) -> SidebarRowKey {
        if let section { return SidebarRowKey(section: section, group: nil, entryID: id) }
        if let selection, selection.entryID == id { return selection }
        return .library(id)
    }

    /// Selects and reveals the entry `id`'s row from
    /// ``preferredRow(of:in:)`` — what every reveal, and every selection made
    /// other than by clicking a row, lands on — answering that row, or `nil`
    /// when nothing would list the entry, which changes nothing.
    ///
    /// An entry any section lists — a retained one included — relaxes
    /// nothing. One listed nowhere is revealed once the filter attributes
    /// hiding it, and the search when it does, are dropped — and only when
    /// dropping them lists it, decided before either changes.
    @discardableResult
    func selectRevealing(_ id: UUID, in section: SidebarSectionID? = nil) -> SidebarRowKey? {
        guard let entry = entries.first(where: { $0.id == id }) else { return nil }
        let preferred = preferredRow(of: id, in: section)
        if let row = sidebarLayout.revealTarget(preferred) {
            select(row)
            return row
        }
        var options = sidebarOptions
        if let subject = sidebarContext.subject(of: entry) { options.filter = options.filter.admitting(subject) }
        let search = sidebarSearch.admits(entry.name) ? sidebarSearch : SidebarNameSearch()
        guard let row = sidebarLayout(options: options, search: search).revealTarget(preferred) else { return nil }
        sidebarOptions = options
        sidebarSearch = search
        select(row)
        return row
    }

    /// Selects and reveals the arrival `id`'s row from
    /// ``preferredRow(of:in:)`` unless ``isWatchingArrival``, so one starting
    /// mid-operation can't take the sidebar's focus from the one the user is
    /// already watching. A filter hiding it everywhere relaxes nothing: the
    /// selection stays where the user can see it.
    func selectArrival(_ id: UUID, in section: SidebarSectionID? = nil) {
        guard !isWatchingArrival, let row = sidebarLayout.revealTarget(preferredRow(of: id, in: section))
        else { return }
        select(row)
    }

    /// Selects the row an import was decided as, `start` — in `section` when
    /// its folder took it — unless ``isWatchingArrival``: an arrival just
    /// started on an arrival's terms (``selectArrival(_:in:)``), anything else
    /// revealed — a bundle in the library Kernova can't read or has not read
    /// yet, which no folder takes, in the library.
    func selectImport(_ start: VMImportStart, in section: SidebarSectionID?) {
        guard !isWatchingArrival else { return }
        switch start {
        case .started(let arrival): selectArrival(arrival.id, in: section)
        case .existing, .joined: selectRevealing(start.id, in: section)
        case .unreadable, .pending: selectRevealing(start.id)
        }
    }

    /// Whether the selection is an arrival or an import whose read has not
    /// landed, which a selection made for anything starting, or for an
    /// import landing, leaves where it is.
    var isWatchingArrival: Bool {
        switch selectedEntry {
        case .arriving?, .pendingImport?: true
        case .vm?, .unreadable?, .pending?, nil: false
        }
    }

    /// Selects `row`, owing it a reveal.
    private func select(_ row: SidebarRowKey) {
        selection = row
        isRevealPending = true
    }

    /// Selects what a library read lands on when nothing listed is selected:
    /// the last-selected row as ``SidebarLayout/resolve(_:)`` finds it, else
    /// — once `fallingBackToFirstRow` — the first row. Restoring is no reveal,
    /// so it opens no collapsed section.
    func restoreSelection(fallingBackToFirstRow: Bool) {
        guard selectedID == nil || !entries.contains(where: { $0.id == selectedID }) else { return }
        if let saved = preferences.sidebarSelection, let row = sidebarLayout.resolve(saved) {
            selection = row
            logger.log(.debug, "Restored the last-selected sidebar row for \(row.entryID.uuidString)")
        } else if fallingBackToFirstRow {
            selection = firstShownRow
        }
    }

    /// The first row the sidebar lists.
    var firstShownRow: SidebarRowKey? { sidebarLayout.rowKeys.first }

    /// The selected row, whichever kind it is.
    var selectedEntry: LibraryEntry? {
        entries.first { $0.id == selectedID }
    }

    /// The selected row when it is a VM.
    var selectedInstance: VMInstance? { selectedEntry?.vm }

    /// Whether anything is doing work that terminating would destroy rather
    /// than suspend or wait out — a bundle still being created, cloned or
    /// imported, or a VM whose operation a quit interrupts
    /// (``VMLifecycle/QuitStanding/interrupts``): a start, restore, install,
    /// Force Stop or copy out of a VM at rest.
    var hasUninterruptibleWork: Bool {
        !arrivals.isEmpty || instances.contains { $0.lifecycle.quit == .interrupts }
    }

    /// Whether a quit has to wait before the process may exit: a VM whose
    /// operation a quit waits out (``VMLifecycle/QuitStanding/waitsOut``), or
    /// an arrival publishing or withdrawing its bundle.
    var quitMustWaitOut: Bool {
        arrivals.contains { $0.stage == .publishing || $0.stage == .withdrawing }
            || instances.contains { $0.lifecycle.quit == .waitsOut }
    }

    /// One termination, from the quit that asked for it to the process's end
    /// or what turned it back.
    struct TerminationAttempt: Equatable {
        /// Resolves once the quit is taken: success when the gate commits, the
        /// refusal when AppKit turns the quit away.
        let taken = VMOutcome()
        /// Resolves when the termination is decided: success once every save
        /// landed, the failure that called the quit off otherwise.
        let ended = VMOutcome()
    }

    /// Where the app's termination is.
    enum Termination: Equatable {
        case notBegun
        /// AppKit has not asked the gate yet, so admission is still open.
        case asking(TerminationAttempt, for: QuitRequest)
        /// The termination save pass runs; `relaunches` is whether the app is
        /// launched again after it exits.
        case saving(TerminationAttempt, relaunches: Bool)
        /// Every VM to be saved was, and AppKit may end the process.
        case leaving(TerminationAttempt, relaunches: Bool)
    }

    private(set) var termination = Termination.notBegun

    /// Whether a termination is on its way to ending the process — while it
    /// is, admission refuses every operation the termination did not ask for.
    var isTerminating: Bool {
        switch termination {
        case .saving, .leaving: true
        case .notBegun, .asking: false
        }
    }

    /// Records that AppKit is to be asked to terminate, for `request`.
    func askForTermination(for request: QuitRequest) -> TerminationAttempt {
        assert(termination == .notBegun)
        let attempt = TerminationAttempt()
        termination = .asking(attempt, for: request)
        return attempt
    }

    /// Makes a pending ask `request`'s when only the last window closing asked,
    /// so that it no longer depends on the windows.
    func strengthenTerminationAsk(to request: QuitRequest) {
        guard case .asking(let attempt, .lastWindowClosed) = termination else { return }
        termination = .asking(attempt, for: request)
    }

    /// Begins the app's termination: the one asked for, or a new one.
    func commitTermination(relaunches: Bool) {
        let attempt: TerminationAttempt
        switch termination {
        case .notBegun: attempt = TerminationAttempt()
        case .asking(let asked, _): attempt = asked
        case .saving, .leaving:
            assertionFailure("A termination is already under way")
            return
        }
        termination = .saving(attempt, relaunches: relaunches)
        attempt.taken.resolve(.success(()))
    }

    /// Has the app launched again after the save pass under way.
    func relaunchAfterTermination() {
        guard case .saving(let attempt, _) = termination else {
            assertionFailure("No save pass to relaunch after")
            return
        }
        termination = .saving(attempt, relaunches: true)
    }

    /// Gives up a pending ask, for `failure`.
    func dropTerminationAsk(_ failure: any Error) {
        guard case .asking(let attempt, _) = termination else {
            assertionFailure("No pending ask to drop")
            return
        }
        termination = .notBegun
        attempt.taken.resolve(.failure(failure))
    }

    /// Records that every VM the termination saves was saved.
    func finishTerminationSaves() {
        guard case .saving(let attempt, let relaunches) = termination else {
            assertionFailure("No save pass to finish")
            return
        }
        termination = .leaving(attempt, relaunches: relaunches)
        attempt.ended.resolve(.success(()))
    }

    /// Calls the termination off for `failure`.
    func callOffTermination(_ failure: any Error) {
        guard case .saving(let attempt, _) = termination else {
            assertionFailure("No save pass to call off")
            return
        }
        termination = .notBegun
        attempt.ended.resolve(.failure(failure))
    }

    /// What keeps this process from passing a host USB accessory through to a
    /// guest, or `nil` when nothing does.
    var usbPassthroughGap: USBAccessoryPassthrough.Gap? { lifecycle.usbAccessoryPassthrough.gap }

    /// The VM claiming the identity (``VMInstance/claimsIdentity``) that
    /// bringing `instance` up under `configuration` would duplicate, unless
    /// `override` waives it.
    func identityConflict(
        for instance: VMInstance, bringingUp configuration: VMConfiguration,
        override: VMIdentityOverride
    ) -> VMIdentityConflict? {
        liveIdentities.conflict(for: instance, bringingUp: configuration, override: override)
    }

    var customOrder: [UUID] = []

    /// The unreadable config files already reported through
    /// ``onUnreadableFilesFound``, so a file that stays unreadable does not
    /// open the check again at every read.
    var unreadableReports = UnreadableFileReports()

    /// Whether a read recorded a newly unreadable file that
    /// ``reportNewlyUnreadable()`` has not yet reported.
    var owesUnreadableReport = false

    /// The VMs already reported as having a live guest while the directory
    /// they were read from is no longer at their bundle path
    /// (``reconcileWithDisk()``).
    var reportedBundlesLeft: Set<UUID> = []

    /// Bundle names already reported as holding an identifier the library
    /// knows at another bundle, so a bundle that stays a duplicate is not
    /// reported at every `reconcileWithDisk()`, nor listed as pending while
    /// it is read again.
    var reportedDuplicateBundles: Set<String> = []

    /// The read under way for each bundle in the VMs directory, by
    /// ``VMBundleIdentity/nameKey(_:)`` (``BundleRead``).
    @ObservationIgnored var bundleReads: [String: BundleRead] = [:] {
        didSet { if bundleReads.count < oldValue.count { resumeReadWaiters() } }
    }

    /// Whoever waits for the next read to be scanned, land or be dropped
    /// (``nextReadEnds()``), each resumed once.
    @ObservationIgnored var readWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    // MARK: - Directory Watcher

    var directoryWatcher: VMDirectoryWatcher?

    /// The app activation the directory watcher reconciles on.
    let appActivation: HostNotification

    /// The host pasteboard every VM's clipboard publishes to and polls.
    let hostPasteboard: any ClipboardPasteboard

    /// What the app bundle ships, which every VM the library builds is
    /// handed.
    package let bundleProducts: AppBundleProducts

    /// The SHA-256 of the guest agent payload bundled for each guest OS
    /// (``BundledGuestAgents/payloadHashes()``), which the sidebar's guest
    /// agent bucket judges a VM's agents by; empty until hashed, which the
    /// library starts as it is made.
    private(set) var bundledPayloadHashes: [VMGuestOS: Data] = [:]

    // MARK: - Initialization

    init(
        storageService: any VMStorageProviding,
        machineFiles: any VMBundleMachineFileWorking,
        lifecycle: VMLifecycleCoordinator,
        preferences: AppPreferences,
        vmnetNetworks: VmnetNetworkService,
        arpTable: any ARPTableReading,
        entitlements: EntitlementService,
        networks: VMNetworkDirectory,
        organization: VMOrganizationDirectory,
        guestAccountPasswords: any GuestAccountPasswordStoring =
            InMemoryGuestAccountPasswordStore(),
        virtualizationHost: any VirtualizationHostProviding,
        bridgedInterfaces: any BridgedInterfaceProviding,
        appActivation: HostNotification,
        hostPasteboard: any ClipboardPasteboard,
        bundleProducts: AppBundleProducts
    ) {
        self.bundleProducts = bundleProducts
        self.storageService = storageService
        self.virtualizationHost = virtualizationHost
        self.bridgedInterfaces = bridgedInterfaces
        self.appActivation = appActivation
        self.hostPasteboard = hostPasteboard
        self.networks = networks
        self.organization = organization
        self.guestAccountPasswords = guestAccountPasswords
        self.lifecycle = lifecycle
        self.preferences = preferences
        self.entitlements = entitlements
        self.sidebarOptions = preferences.sidebarViewOptions
        self.removableMedia = VMRemovableMediaReconciler(lifecycle: lifecycle)
        let guestAddresses = GuestAddressObserver(
            reader: arpTable, vmnetNetworks: vmnetNetworks, entitlements: entitlements)
        self.guestAddresses = guestAddresses
        let macAddresses = VMMACAddressRegistry()
        self.macAddresses = macAddresses
        self.liveIdentities = VMLiveIdentities(macAddresses: macAddresses, preferences: preferences)
        let configurationPolicy = VMLibraryConfigurationPolicy(
            macAddresses: macAddresses, liveIdentities: liveIdentities, removableMedia: removableMedia,
            guestAddresses: guestAddresses)
        self.configurationPolicy = configurationPolicy
        self.bundleFactory = VMBundle.Factory(
            machineFiles: machineFiles, configurationPolicy: configurationPolicy)

        // Assigned after every stored property is set: each closure — and the
        // roster — references the library, which cannot be named before then.
        removableMedia.onSettle = { [weak self] permit, media in
            self?.settleRemovableMedia(permit, toLive: media)
        }
        removableMedia.onFailure = { [weak self] error, instance in
            self?.presentError(error, failing: .changeSettings(of: instance), about: .vm(instance))
        }
        macAddresses.roster = self
        liveIdentities.roster = self
        guestAddresses.roster = self
        configurationPolicy.onNamingInputsMoved = { [weak self] in self?.reassignNames() }
        Task { [weak self, agents = bundleProducts.guestAgents] in
            let hashes = await agents.payloadHashes()
            self?.bundledPayloadHashes = hashes
        }
    }

    // MARK: - Adoption

    /// One VM bundle as read from disk, before it becomes a `VMInstance`.
    ///
    /// `VMInstance` is `@MainActor`, so the read and the model construction have
    /// to be separable: this is what crosses back from the reading task.
    struct ScannedBundle: Sendable {
        let read: VMBundleRead
        let rest: VMLifecycle.Rest

        var url: URL { read.files.url }
    }

    /// What ``adopt(_:publishing:into:)`` did with a bundle.
    enum Adoption {
        /// The bundle became a VM — a new row, or the arrival that wrote it.
        case adopted(VMInstance)
        /// The VM was already built from this bundle.
        case alreadyAdopted(VMInstance)
        /// The bundle is the one `arrival` is publishing, which only that
        /// arrival's own pipeline adopts.
        case publishing(VMArrival)
        /// Another bundle already holds this identifier; this one was reported
        /// and left out. `existing` is `nil` when the holder is no VM.
        case duplicate(of: VMInstance?, at: URL)
    }

    /// Turns a bundle read from disk into library membership, keyed by the
    /// identifier it carries — the one decision launch, reconcile and
    /// publication all take.
    ///
    /// An arrival's row becomes a VM only when its own pipeline passes it as
    /// `arrival`, replaced in place to keep its place and selection; that
    /// pipeline is what decides whether a cancel taken during the rename
    /// leaves any VM at all. A VM already built from the bundle — the
    /// directory ``VMBundle/identity`` names — is left alone, and a second
    /// bundle holding a known identifier is reported once, by its own name,
    /// and not adopted.
    ///
    /// A VM is never pointed at another directory: the first bundle adopted
    /// for an identifier is the VM's for as long as it is listed, and a
    /// rename or a move of it within its volume is followed in place
    /// (``reconcileWithDisk()``). Which bundle that is turns on no read's
    /// timing once the identifier has been bound: a read of any other bundle
    /// holding it lands after the bound one's.
    ///
    /// Changes `entries`, a copy ``changeEntries(_:)`` hands a batch.
    ///
    /// `identity` is the directory at `scanned`'s URL, taken on the main actor
    /// once the read has landed (``VMBundle/identity``).
    func adopt(
        _ scanned: ScannedBundle, identity: VMBundleIdentity?, publishing arrival: VMArrival? = nil,
        into entries: inout [LibraryEntry]
    ) -> Adoption {
        let url = scanned.url
        guard let index = entries.firstIndex(where: { $0.id == scanned.read.configuration.id })
        else {
            let instance = makeInstance(scanned, identity: identity)
            entries.append(.vm(instance))
            return .adopted(instance)
        }
        switch entries[index] {
        case .arriving(let holder):
            guard isSameBundle(holder.destinationURL, url) else {
                return reportDuplicate(at: url, heldAt: holder.destinationURL, by: holder.name, existing: nil)
            }
            guard holder === arrival else { return .publishing(holder) }
            let instance = makeInstance(scanned, identity: identity)
            entries[index] = .vm(instance)
            return .adopted(instance)
        case .unreadable, .pending, .pendingImport:
            return reportDuplicate(
                at: url, heldAt: entries[index].bundleRowURL ?? url, by: entries[index].name, existing: nil)
        case .vm(let instance):
            if instance.bundle.isBundle(identifiedAs: identity) { return .alreadyAdopted(instance) }
            return reportDuplicate(at: url, heldAt: instance.bundleURL, by: instance.name, existing: instance)
        }
    }

    /// Hands the selection a row of `left` — a bundle that was no VM — held
    /// to the VM its bundle became, or to the first entry, once the rows have
    /// left ``entries``.
    func handOffSelection(from left: [LibraryEntry]) {
        for row in left where selectedID == row.id {
            guard let bundleURL = row.bundleRowURL else { continue }
            selectedID = instances.first { isSameBundle($0.bundleURL, bundleURL) }?.id ?? entries.first?.id
        }
    }

    /// Replaces `arrival`'s row with the unreadable row of `bundle`, the
    /// bundle it published, which a read refuses — in place, keeping the row's
    /// place and selection as ``adopt(_:publishing:into:)`` keeps them for a VM —
    /// and asks for the check about it as for any newly unreadable bundle.
    ///
    /// The arrival's own pipeline is the one caller, as it is the one that
    /// adopts a readable bundle it published
    /// (``Adoption/publishing(_:)``).
    func admitUnreadable(_ bundle: UnreadableBundle, publishedBy arrival: VMArrival) {
        guard let index = entries.firstIndex(where: { $0.arrival === arrival }) else { return }
        let row = UnreadableVM(bundle)
        let wasSelected = selectedID == arrival.id
        entries[index] = .unreadable(row)
        persistOrder()
        if wasSelected { selectedID = row.id }
        recordUnreadable([bundle.file], under: bundle.url)
        reportNewlyUnreadable()
    }

    /// Whether two URLs name one bundle on disk, however each is spelled; a URL
    /// with no bundle at it names none.
    func isSameBundle(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let identity = storageService.bundleIdentity(at: lhs) else { return false }
        return identity == storageService.bundleIdentity(at: rhs)
    }

    /// The row listing the bundle directory at `url`, however the URL spells
    /// it: the VM bound to that directory, or the row the bundle has while it
    /// is no VM — one a read refuses, or one not read yet. `nil` where no row
    /// lists it, as for any bundle outside the VMs directory. Reads nothing in
    /// the bundle.
    func entry(listingBundleAt url: URL) -> LibraryEntry? {
        guard let identity = storageService.bundleIdentity(at: url) else { return nil }
        return entries.first { entry in
            switch entry {
            case .vm(let instance): instance.bundle.isBundle(identifiedAs: identity)
            case .arriving, .pendingImport: false
            case .unreadable, .pending:
                entry.bundleRowURL.flatMap(storageService.bundleIdentity(at:)) == identity
            }
        }
    }

    /// Reports the bundle at `url`, which holds an identifier the bundle at
    /// `holder` — the library's `holderName` — already holds, and is not
    /// added, once per bundle name. Each bundle is named by its folder name,
    /// which no two in the VMs directory share.
    func reportDuplicate(
        at url: URL, heldAt holder: URL, by holderName: String, existing: VMInstance?
    ) -> Adoption {
        let bundleName = url.deletingPathExtension().lastPathComponent
        if reportedDuplicateBundles.insert(bundleName).inserted {
            surfaceNotice(
                "\u{201C}\(url.lastPathComponent)\u{201D} holds the same identifier as \u{201C}\(holder.lastPathComponent)\u{201D}, "
                    + "the bundle of \u{201C}\(holderName)\u{201D} in the library, so Kernova didn\u{2019}t add it.",
                title: "Duplicate Virtual Machine", about: .library)
        }
        return .duplicate(of: existing, at: url)
    }

    /// Builds the instance for a bundle read from disk, wired to this library,
    /// and records the directory it is bound to
    /// (``AppPreferences/vmBundleFileNumbers``).
    private func makeInstance(_ scanned: ScannedBundle, identity: VMBundleIdentity?) -> VMInstance {
        let instance = VMInstance(
            bundle: bundleFactory.make(scanned.read, identity: identity), rest: scanned.rest,
            preferences: preferences, hostPasteboard: hostPasteboard, bundleProducts: bundleProducts)
        wireHooks(for: instance)
        recordUnreadable(of: scanned.read)
        if let fileNumber = identity?.fileNumber, preferences.vmBundleFileNumbers[instance.id] != fileNumber {
            preferences.vmBundleFileNumbers[instance.id] = fileNumber
        }
        return instance
    }

    /// Records the files `read` left in place for the check
    /// (``recordUnreadable(_:under:)``).
    private func recordUnreadable(of read: VMBundleRead) {
        for unreadable in read.unreadableFiles {
            logger.log(
                .error,
                "'\(read.configuration.name, privacy: .public)' left \(unreadable.fileName, privacy: .public) in place: \(String(describing: unreadable.problems), privacy: .public)"
            )
        }
        recordUnreadable(read.unreadableFiles, under: read.files.url)
    }

    // MARK: - Arrival Rows

    /// Adds `arrival`'s row. Selecting it is the caller's
    /// (``selectArrival(_:in:)``), once whatever lists it is in place.
    func register(_ arrival: VMArrival) {
        changeEntries { entries in
            entries.append(.arriving(arrival))
            sort(&entries)
        }
        persistOrder()
    }

    /// Removes `arrival`'s row — matched by the object, since adoption may
    /// already have replaced it with the VM of the same identifier, which then
    /// stays.
    ///
    /// Only an arrival that became no VM leaves here, so the account answer
    /// held for it goes with it.
    func removeArrival(_ arrival: VMArrival) {
        guard let index = entries.firstIndex(where: { $0.arrival === arrival }) else { return }
        entries.remove(at: index)
        persistOrder()
        reconcileSelection()
        guestAccountPasswords.remove(for: arrival.id)
    }

    // MARK: - Pending Import Rows

    /// Adds `pending`'s row, which nothing but the user selects: its import is
    /// selected once it lands as a row (``remove(_:landedAs:in:)``).
    func register(_ pending: PendingImport) {
        changeEntries { entries in
            entries.append(.pendingImport(pending))
            sort(&entries)
        }
    }

    /// Removes `pending`'s row as its import lands as `start` — the row it was
    /// decided as, in `section` when its folder took it — or as nothing.
    ///
    /// `start` is selected as any import is (``selectImport(_:in:)``), so a
    /// selection on the removed row passes to it; one nothing took moves as
    /// off any removed row (``reconcileSelection(with:)``).
    func remove(
        _ pending: PendingImport, landedAs start: VMImportStart? = nil, in section: SidebarSectionID? = nil
    ) {
        entries.removeAll { $0.pendingImport === pending }
        if let start { selectImport(start, in: section) }
        reconcileSelection()
    }

    /// Drops `instance` from the library, moving the selection off it onto
    /// the first row the sidebar shows.
    func evict(_ instance: VMInstance) {
        entries.removeAll { $0.vm === instance }
        forget([instance])
    }

    /// Moves the selection off `evicted`, VMs that have left ``entries``, onto
    /// the first row the sidebar shows, and drops what is held for them —
    /// the read under way of each one's bundle included, which says nothing
    /// the library keeps once the VM has left it.
    func forget(_ evicted: [VMInstance]) {
        reconcileSelection()
        for instance in evicted {
            // Nothing left can ask for the account, so nothing may still hold
            // the answer — whichever way the VM left, and whether or not its
            // bundle survived the departure.
            guestAccountPasswords.remove(for: instance.id)
            dropRead(of: instance.bundleURL)
            reportedBundlesLeft.remove(instance.id)
        }
    }

    // MARK: - Reorder

    /// Moves rows in the sidebar list and persists the new order.
    func moveEntries(fromOffsets source: IndexSet, toOffset destination: Int) {
        entries.moveSubranges(RangeSet(source.rangeView), to: destination)
        persistOrder()
        logger.log(.notice, "Reordered VMs in sidebar")
    }

    /// Sorts `entries` by custom order, falling back to `createdAt` for
    /// unordered ones, and to the end for an unordered row with no creation
    /// date.
    func sort(_ entries: inout [LibraryEntry]) {
        let orderMap = Dictionary(zip(customOrder, customOrder.indices), uniquingKeysWith: { first, _ in first })
        entries.sort { lhs, rhs in
            switch (orderMap[lhs.id], orderMap[rhs.id]) {
            case let (.some(l), .some(r)):
                return l < r
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            case (.none, .none):
                return (lhs.configuration?.createdAt ?? .distantFuture)
                    < (rhs.configuration?.createdAt ?? .distantFuture)
            }
        }
    }

    /// Snapshots the current row order into customOrder and persists it via `AppPreferences.vmOrder`.
    func persistOrder() {
        customOrder = entries.map(\.id)
        preferences.vmOrder = customOrder
    }

    // MARK: - Guest Account

    /// The password held for the account `instance` owes its guest, or `nil`
    /// when nobody has answered for it yet.
    func heldGuestAccountPassword(for instance: VMInstance) -> GuestAccountPassword? {
        guestAccountPasswords.password(for: instance.id)
    }

    /// Holds `password` as the answer for the account the VM identified by
    /// `id` owes its guest — or will, once the arrival writing it is adopted —
    /// replacing whatever was held.
    func holdGuestAccountPassword(_ password: GuestAccountPassword, for id: UUID) {
        guestAccountPasswords.set(password, for: id)
    }

    /// Ends the account `instance` owes its guest: the persisted intent and the
    /// held password, together.
    ///
    /// One call for both halves, because either left behind outlives the account
    /// it describes — the intent as a question about an account that can never be
    /// created, the password as a secret nothing will ever spend.
    ///
    /// The intent is written first, under `permit`, and the password dropped
    /// only once it landed, so a write that is refused or not saved leaves both
    /// halves as they were — and the caller, whose operation this retraction
    /// is a step of, reports the outcome.
    func retractGuestAccount(_ permit: borrowing VMEditPermit) -> SettingsWrite {
        let instance = permit.instance
        let outcome = updateConfiguration(permit) { $0.pendingGuestAccount = nil }
        guard case .saved = outcome else {
            logger.log(
                .notice,
                "Kept the guest account for '\(instance.name, privacy: .public)': the retraction did not land"
            )
            return outcome
        }
        guestAccountPasswords.remove(for: instance.id)
        return outcome
    }

    // MARK: - Settings Writes

    /// Connects `instance`'s hooks to this library.
    ///
    /// Called at every `VMInstance` construction site the library and its
    /// adapter own.
    func wireHooks(for instance: VMInstance) {
        // Every closure is stored on `instance` or on the activity it owns, so it
        // must capture it weakly:
        // a strong capture forms a self-retain cycle that leaks the VMInstance after
        // it's removed from `entries`.
        instance.onUpdateConfiguration = { [weak self] permit, mutate in
            guard let self else { return .refused(.noLibrary) }
            return self.updateConfiguration(permit, mutate: mutate)
        }
        instance.onUpdateSettings = { [weak self] permit, configuration, hostState in
            guard let self else { return .refused(.noLibrary) }
            return self.updateSettings(permit, configuration: configuration, hostState: hostState)
        }
        instance.peers = self
        // Wired here so it fires regardless of which window is open.
        instance.onCurrentAgentsArrived = { [weak self, weak instance] scopes in
            guard let self, let instance else { return }
            self.onCurrentAgentsArrived?(instance, scopes)
        }
        instance.onGuestPoweredOff = { [weak self, weak instance] in
            guard let self, let instance else { return }
            self.onGuestPoweredOff?(instance)
        }
        instance.onNetworkAttachmentChanged = { [weak self] in
            self?.guestAddresses.watch()
        }
        instance.readGuestAddress = { [weak self] instance in
            self?.guestAddresses.reading(for: instance) ?? .unobservable(.notObservable)
        }
        // An Ephemeral Mode VM's session ends in the return to its baseline.
        instance.activity.onUnsettledSession = { [weak self, weak instance] in
            guard let self, let instance else { return [] }
            return self.onUnsettledSession?(instance) ?? []
        }
        instance.activity.onRunLockReleased = { [weak self, weak instance] in
            guard let self, let instance else { return }
            // A directory no longer at its path is not the VM's: the VM, at
            // rest now, leaves the library on the next pass.
            guard instance.bundle.isAtItsPath else {
                Task { self.reconcileWithDisk() }
                return
            }
            self.recordUnreadable(instance.bundle.rereadUnreadableFiles(), under: instance.bundleURL)
            self.reportNewlyUnreadable()
        }
        instance.activity.onCatchUpOwed = { [weak self, weak instance] in
            guard let self, let instance else { return }
            self.requestCatchUpRead(of: instance)
        }
        // The title is Apple's account of `virtualMachine(_:didStopWithError:)`:
        // "Tells the delegate that the VM stopped because of an error."
        instance.activity.onSessionStoppedWithError = { [weak self, weak instance] message in
            guard let self, let instance else { return }
            self.surfaceNotice(
                message, title: "\u{201C}\(instance.name)\u{201D} Stopped Because of an Error",
                about: .vm(instance))
        }
        // A session whose guest has just started takes back the accessories
        // paired with it, and is a guest whose address can be watched.
        instance.activity.onSessionStarted = { [weak self, weak instance] in
            guard let self, let instance else { return [] }
            self.guestAddresses.watch()
            return self.onSessionStarted?(instance) ?? []
        }
    }

    /// How a settings write ended.
    package enum SettingsWrite {
        /// The change is committed to the bundle — or it changed nothing.
        case saved
        /// Nothing changed.
        case refused(SettingsRefusal)
        /// A file's write failed, which the library has already presented;
        /// memory equals what each file holds.
        case notSaved(SettingsWriteFailure)

        /// Throws whatever kept the write from landing, for a write that is a
        /// step of a larger operation.
        package func get() throws {
            switch self {
            case .saved: return
            case .refused(let refusal): throw refusal
            case .notSaved(let failure): throw failure
            }
        }
    }

    /// A settings write that did not land whole: the VM it was for, the file
    /// whose write failed, and the files the same write had already committed.
    package struct SettingsWriteFailure: LocalizedError {
        enum File: Sendable, Equatable {
            case configuration
            case hostState
        }

        let vmName: String
        let failed: File
        let landed: [File]
        let underlying: any Error

        package var errorDescription: String? {
            guard !landed.isEmpty else {
                return "The change to \u{201C}\(vmName)\u{201D} wasn\u{2019}t saved: \(underlying.localizedDescription)"
            }
            return "The change to \u{201C}\(vmName)\u{201D} was saved only in part \u{2014} its configuration changed, "
                + "but Kernova\u{2019}s own settings for it did not: \(underlying.localizedDescription)"
        }
    }

    /// Why the library turned a settings write away.
    package enum SettingsRefusal: LocalizedError {
        /// The change puts the VM on a MAC address another VM holds, or — for
        /// a running VM — onto the network another active VM uses it on.
        case macAddressInUse(VMMACAddressRegistry.MACAddressConflict)
        /// The change has a running VM open a disk image another active VM
        /// has open, with either of them writable.
        case diskImageInUse(VMIdentityConflict)
        /// The write reached no library: the instance was never wired to one,
        /// or the library that wired it is gone.
        case noLibrary
        /// The change moved fields its permit may not write.
        case outsidePermit(VMStateFieldRefusal)
        /// Another copy of Kernova holds the VM's bundle.
        case heldByAnotherCopy

        package var errorDescription: String? {
            switch self {
            case .macAddressInUse: "Another virtual machine holds that MAC address."
            case .diskImageInUse(let conflict): conflict.errorDescription
            case .noLibrary: "No library is available to write this virtual machine\u{2019}s settings."
            case .outsidePermit:
                "The virtual machine\u{2019}s current state doesn\u{2019}t allow this change."
            case .heldByAnotherCopy:
                "The virtual machine is in use by another copy of Kernova."
            }
        }
    }

    /// Thrown out of a commit when the caller's `mutate` threw, which leaves
    /// the file as it was; the caller's own error travels beside it.
    private struct MutateThrew: Error {}

    /// How a configuration commit ended, before the host-state half of an
    /// ``updateSettings(_:configuration:hostState:)`` runs.
    private enum ConfigurationCommit {
        /// Committed; `wrote` says whether the change moved what the file holds.
        case committed(wrote: Bool)
        /// Refused or not saved.
        case stopped(SettingsWrite)
    }

    /// Commits a mutation of the configuration of the VM `permit` writes
    /// through ``VMBundle/StateFiles/commitConfiguration(_:)``, answering its
    /// refusal or failure as a ``SettingsWrite``.
    ///
    /// `mutate` applies to what `config.json` holds, not to memory, so a field
    /// another process changed since this one last read survives. A refusal
    /// changes nothing and is the caller's to render. A save that fails
    /// is presented, and memory stays equal to the file.
    ///
    /// `mutate` runs inside the coordinated write, so it must be pure. It may
    /// refuse by throwing, judged on what `config.json` holds; the error is
    /// thrown on and nothing changed.
    @discardableResult
    func updateConfiguration<Failure: Error>(
        _ permit: borrowing VMEditPermit, mutate: (inout VMConfiguration) throws(Failure) -> Void
    ) throws(Failure) -> SettingsWrite {
        switch try commitConfiguration(permit, mutate: mutate) {
        case .committed: .saved
        case .stopped(let write): write
        }
    }

    /// Commits a mutation of the configuration as a write of the operation
    /// `context` holds the VM for, then drives a `removableMedia` change into
    /// that operation's live session before answering — the reconcile a
    /// settled live VM launches, run inside the operation.
    func updateConfiguration(
        in context: borrowing VMOperationContext, mutate: (inout VMConfiguration) -> Void
    ) async -> SettingsWrite {
        let old = context.instance.bundle.configuration
        if case .stopped(let write) = commitConfiguration(context.permit, mutate: mutate) {
            return write
        }
        if VMConfiguration.removableMediaChanged(old: old, new: context.instance.bundle.configuration) {
            await removableMedia.reconcile(context)
        }
        return .saved
    }

    /// ``updateConfiguration(_:mutate:)``'s commit, answering whether the
    /// change moved the file; what `mutate` throws leaves the file as it was
    /// and is thrown on.
    private func commitConfiguration<Failure: Error>(
        _ permit: borrowing VMEditPermit,
        mutate: (inout VMConfiguration) throws(Failure) -> Void
    ) throws(Failure) -> ConfigurationCommit {
        let instance = permit.instance
        var moved: (from: VMConfiguration, to: VMConfiguration)?
        var mutateFailure: Failure?
        do {
            try permit.bundle.commitConfiguration { config in
                let onDisk = config
                do throws(Failure) {
                    try mutate(&config)
                } catch {
                    mutateFailure = error
                    throw MutateThrew()
                }
                moved = config != onDisk ? (onDisk, config) : nil
            }
        } catch let refusal as SettingsRefusal {
            return .stopped(.refused(refusal))
        } catch let refused as VMStateFieldRefusal {
            return .stopped(.refused(outsidePermit(refused, on: instance)))
        } catch let refused as VMAdmissionRefusal where refused.refusal == .heldByAnotherCopy {
            return .stopped(.refused(.heldByAnotherCopy))
        } catch {
            if let mutateFailure { throw mutateFailure }
            let failure = SettingsWriteFailure(
                vmName: instance.name, failed: .configuration, landed: [], underlying: error)
            presentError(failure, failing: .saveSettings(of: instance.name), about: .vm(instance))
            return .stopped(.notSaved(failure))
        }
        guard let moved else { return .committed(wrote: false) }
        VMConfigurationCommitRecord.current?.record(instance.id, from: moved.from, to: moved.to)
        return .committed(wrote: true)
    }

    /// `refused` as the refusal a settings write answers, logged: a write that
    /// moves a field its permit may not write is a caller's mistake.
    private func outsidePermit(
        _ refused: VMStateFieldRefusal, on instance: VMInstance
    ) -> SettingsRefusal {
        logger.log(
            .error,
            "Refused a write to '\(instance.name, privacy: .public)' that moved \(refused.fields.joined(separator: ", "), privacy: .public) outside its permit"
        )
        return .outsidePermit(refused)
    }

    /// Commits a change to the configuration of the VM `permit` writes and one
    /// to its host state, each applied once to what its own file holds.
    ///
    /// The configuration commits first, on ``updateConfiguration(_:mutate:)``'s
    /// terms, and a refusal or failed save there leaves the host state
    /// unattempted. `configuration` may also refuse by throwing, judged on
    /// what `config.json` holds; the error is thrown on and nothing changed. A
    /// host-state save that fails reports, in its ``SettingsWriteFailure``,
    /// whether the configuration landed.
    ///
    /// Both changes run inside their coordinated writes, so they must be pure.
    @discardableResult
    func updateSettings<Failure: Error>(
        _ permit: borrowing VMEditPermit,
        configuration: (inout VMConfiguration) throws(Failure) -> Void,
        hostState: (inout VMHostState) -> Void
    ) throws(Failure) -> SettingsWrite {
        switch try commitConfiguration(permit, mutate: configuration) {
        case .stopped(let write):
            return write
        case .committed(let wrote):
            return commitHostState(permit, landed: wrote ? [.configuration] : [], mutate: hostState)
        }
    }

    /// Commits a change to the host state of the VM `permit` writes, applied
    /// to what `host-state.json` holds; a save that fails is presented, and
    /// memory stays equal to the file.
    ///
    /// `mutate` runs inside the coordinated write, so it must be pure.
    @discardableResult
    func updateHostState(
        _ permit: borrowing VMEditPermit, mutate: (inout VMHostState) -> Void
    ) -> SettingsWrite {
        commitHostState(permit, landed: [], mutate: mutate)
    }

    /// The host-state commit both settings writes end in; `landed` is what the
    /// same write already committed, for the failure to report.
    private func commitHostState(
        _ permit: borrowing VMEditPermit, landed: [SettingsWriteFailure.File],
        mutate: (inout VMHostState) -> Void
    ) -> SettingsWrite {
        let instance = permit.instance
        do {
            try permit.bundle.commitHostState(mutate)
        } catch let refused as VMStateFieldRefusal {
            return .refused(outsidePermit(refused, on: instance))
        } catch let refused as VMAdmissionRefusal where refused.refusal == .heldByAnotherCopy {
            return .refused(.heldByAnotherCopy)
        } catch {
            let failure = SettingsWriteFailure(
                vmName: instance.name, failed: .hostState, landed: landed, underlying: error)
            presentError(failure, failing: .saveSettings(of: instance.name), about: .vm(instance))
            return .notSaved(failure)
        }
        return .saved
    }

    /// Points the removable-media list of the VM `permit` writes at what its
    /// live session actually holds, after the session refused some of the
    /// list it was asked for.
    ///
    /// Commits that one field, as a write of the operation the reconcile runs
    /// in: the running VM already holds the list, and the reconcile that
    /// operation runs is the one that drove it there. A save that fails is
    /// presented and leaves the configuration as the bundle holds it; the live
    /// list stays in ``VMInstance/liveRemovableMedia``.
    func settleRemovableMedia(
        _ permit: borrowing VMEditPermit, toLive media: [RemovableMediaItem]?
    ) {
        let instance = permit.instance
        let old = instance.bundle.configuration.removableMedia
        do {
            try permit.bundle.commitConfiguration { $0.removableMedia = media }
        } catch {
            presentError(error, failing: .saveSettings(of: instance.name), about: .vm(instance))
            return
        }
        guard instance.bundle.configuration.removableMedia != old else { return }
        logger.log(
            .notice,
            "Settled the removable media config for '\(instance.name, privacy: .public)' on its live state after a reconcile error"
        )
    }

    /// Commits the configuration a snapshot revert installs, as a write of the
    /// revert `permit` belongs to, ahead of the revert swapping the snapshot's
    /// files into the bundle.
    ///
    /// The snapshot's configuration is applied to what `config.json` holds, so
    /// the VM keeps the name and identity its bundle carries now.
    func commitRevertedConfiguration(
        _ plan: VMSnapshotRestorePlan, _ permit: borrowing VMEditPermit
    ) throws {
        try permit.bundle.commitConfiguration {
            $0 = $0.adoptingSnapshotState(plan.configuration)
        }
    }

    /// The single entry point for any change to what a VM takes its USB
    /// accessories back from — the attach and detach verbs, the prompt's
    /// answer, and the settings row's remove button alike.
    ///
    /// Commits the mutation to the pairings file of the VM `permit` writes; a
    /// mutation that changes nothing writes nothing. Throws when the write
    /// fails, leaving the pairings as the bundle holds them.
    func updateUSBPairings(
        _ permit: borrowing VMEditPermit,
        mutate: (inout USBAccessoryPairingSet) -> Void
    ) throws {
        let instance = permit.instance
        do {
            try permit.bundle.commitUSBPairings(mutate)
        } catch let refused as VMAdmissionRefusal {
            throw refused
        } catch {
            logger.log(
                .error,
                "Failed to save the USB accessory pairings for '\(instance.name, privacy: .public)': \(error.localizedDescription, privacy: .public)"
            )
            throw error
        }
    }

    /// Pairs `pairing` with the VM `permit` writes, moving it off every other
    /// VM that holds it first, each under a ``VMEditClasses/pairingRules``
    /// edit of its own; throws ``PairingMoveRefused`` when one of those VMs'
    /// state refuses the edit, leaving the target unpaired.
    func pairUSBAccessory(_ pairing: USBAccessoryPairing, _ permit: borrowing VMEditPermit) throws {
        for other in instances
        where other !== permit.instance && other.usbPairings.pairing(forKey: pairing.key) != nil {
            do {
                try other.activity.edit(.pairingRules) { otherPermit in
                    try updateUSBPairings(otherPermit) { $0.remove(key: pairing.key) }
                }
            } catch let refused as VMAdmissionRefusal {
                throw PairingMoveRefused(holder: other, refusal: refused)
            }
        }
        try updateUSBPairings(permit) { $0.upsert(pairing) }
    }

    /// A pairing move refused by the state of the VM that held the pairing.
    struct PairingMoveRefused: Error {
        let holder: VMInstance
        let refusal: VMAdmissionRefusal
    }

    // MARK: - Error Handling

    /// Hands `error`, which `action` ended with, to ``onFailure``.
    func presentError(_ error: any Error, failing action: FailedAction, about subject: AlertSubject) {
        onFailure?(error, action, subject)
    }

    /// Hands `message`, headed `title`, to ``onNotice``.
    func surfaceNotice(_ message: String, title: String, about subject: AlertSubject) {
        onNotice?(title, message, subject)
    }
}

/// The host's bridgeable interfaces, enumerated on first ask and kept for
/// the one projection pass that asked.
@MainActor
private final class HostInterfaceEnumeration {
    private let provider: any BridgedInterfaceProviding
    private var enumerated: [BridgedInterface]?

    init(provider: any BridgedInterfaceProviding) {
        self.provider = provider
    }

    func interfaces() -> [BridgedInterface] {
        if let enumerated { return enumerated }
        let interfaces = provider.interfaces()
        enumerated = interfaces
        return interfaces
    }
}
