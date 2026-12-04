import Foundation
import KernovaCommandModel
import KernovaKit
import KernovaLogging

/// How bundles on disk become library membership: the library read, the
/// directory-watched reconcile, and the arrival pipeline that publishes a
/// create, clone or import. Every path ends in ``VMLibrary/adopt(_:publishing:into:)``.
///
/// Every read the library takes of a bundle for membership or for catching a
/// VM up with another copy of Kernova goes through one path: a read of its own
/// off the main actor (``requestRead(of:purpose:)``), settled on the main
/// actor as it lands. A read waits as long as another process's write claim
/// on its bundle lasts, and holds back nothing but that bundle's row and what
/// awaits the read: the launch, for a read it asked for (``startLibrary()``),
/// and a catch-up.
extension VMLibrary {
    /// Lists the VMs directory, gives every bundle a row and asks for its
    /// read, keeps the library in step with the directory as
    /// ``VMDirectoryWatcher`` triggers, and returns once every read the
    /// listing asked for has landed — answering the VMs those reads adopted
    /// whose host state, as read, marks them to start automatically
    /// (``VMHostState/startsAutomaticallyOnLaunch``).
    ///
    /// The window shows each bundle's row from the listing on, and each
    /// readable bundle as its VM once its own read lands. What awaits this
    /// call — every automation front door (``LibraryReadiness``) and the
    /// launch's start of the marked VMs — meets the library only once every
    /// bundle listed at launch has been read, however long another process's
    /// write claim on one of them holds its read back.
    ///
    /// Called once, from `applicationWillFinishLaunching`. Not part of `init`:
    /// everything the initializer does runs before `NSApplication.run()`, so a
    /// library read there sits between process start and the first window. The
    /// watcher starts once every listed bundle's read is asked for, so a
    /// reconcile it triggers joins those reads rather than waiting on them.
    @discardableResult
    func startLibrary() async -> Set<UUID> {
        storageService.reclaimStagedBundles()
        await reclaimInterruptedWork()
        let load = await beginLoad()
        startDirectoryWatcher()
        return await load?.value ?? []
    }

    /// Catches the named networks, the smart groups, and every VM at rest up
    /// with what another copy of Kernova holds and wrote, for a request that
    /// answers about every VM: each VM's bundle through a read of its own
    /// (``requestRead(of:purpose:)``), awaited.
    ///
    /// Run on requests, never on a timer: a hold another copy takes is
    /// learned only by a look such as this one (``VMRunLockHold``).
    func catchUpWithOtherCopies() async {
        networks.reload()
        organization.reload()
        recordUnreadableLibraryFiles()
        reportNewlyUnreadable()
        for read in instances.compactMap(catchUpRead(of:)) { await read.land() }
    }

    /// Catches `instance` alone up with what another copy of Kernova holds and
    /// wrote, through a read of its bundle, reading no library file.
    func catchUp(_ instance: VMInstance) async {
        await catchUpRead(of: instance)?.land()
    }

    /// The read that catches `instance` up, `nil` for a VM a catch-up does
    /// not re-read: one not at rest, or holding its run lock, whose bundle no
    /// other copy can have written (``VMActivity/catchUpTicket()``).
    private func catchUpRead(of instance: VMInstance) -> BundleRead? {
        guard instance.activity.catchUpTicket() != nil else { return nil }
        return requestRead(of: instance.bundleURL, purpose: .refresh)
    }

    /// Records the named networks' and the organization's files as their last
    /// read found them.
    private func recordUnreadableLibraryFiles() {
        if let file = networks.file {
            recordUnreadable([networks.state.unreadable].compactMap { $0 }, under: file.url)
        }
        if let file = organization.file {
            recordUnreadable([organization.state.unreadable].compactMap { $0 }, under: file.url)
        }
    }

    /// Records `unreadable`, the files a read of `instance`'s bundle at rest
    /// could not read, and reports any newly unreadable — unless the
    /// directory the VM was read from is no longer at its path, when
    /// `unreadable` is not evaluated and the VM, at rest, leaves the library
    /// on the next pass.
    func recordReadAtRest(of instance: VMInstance, unreadable: @autoclosure () -> [UnreadableConfigFile]) {
        guard instance.bundle.isAtItsPath else {
            Task { self.reconcileWithDisk() }
            return
        }
        recordUnreadable(unreadable(), under: instance.bundleURL)
        reportNewlyUnreadable()
    }

    /// Removes what an interrupted revert or resume left — a revert's staging
    /// directory and a spent suspend slot — in any listed bundle another copy
    /// of Kernova does not hold.
    ///
    /// Finished before the load, so no VM of this run exists yet and no revert
    /// or resume of its own can be working there. A bundle that arrives later,
    /// or that another copy held, keeps what it holds until a later launch
    /// reclaims it — or, sooner, its next revert stages over the staging
    /// directory, or its next resume from a saved state spends over the spent
    /// slot.
    private func reclaimInterruptedWork() async {
        let storage = storageService
        let bundleFactory = bundleFactory
        await Task.detached(priority: .userInitiated) { [logger] in
            let bundles: [URL]
            do {
                bundles = try storage.listVMBundles()
            } catch {
                // The load that follows lists the directory again and reports
                // it to the user.
                logger.log(
                    .warning,
                    "Could not list the VM bundles to reclaim revert staging and spent suspend slots: \(error.localizedDescription, privacy: .public)"
                )
                return
            }
            bundleFactory.reclaimInterruptedWork(
                in: bundles.map { VMBundleFiles(url: $0, access: storage.bundleFiles) })
        }.value
    }

    // MARK: - Reading Bundles

    /// What a bundle is read through, gathered so the reads can run off the
    /// main actor.
    ///
    /// A bundle enters the library as a VM whole or not at all: one whose
    /// configuration, host state or snapshot manifest cannot be read becomes
    /// an ``UnreadableVM`` instead, so no write can replace a file whose
    /// contents were never known. Pairings are the exception
    /// ``VMBundleFiles/read()`` states.
    struct BundleReader: Sendable {
        let storage: any VMStorageProviding

        func files(at bundleURL: URL) -> VMBundleFiles {
            VMBundleFiles(url: bundleURL, access: storage.bundleFiles)
        }

        /// The one read the library takes of a bundle: whether another copy of
        /// Kernova holds it, asked first, then every state file, in a read
        /// that holds no thread while it waits (``VMBundleFiles/survey()``).
        @concurrent
        func scan(at bundleURL: URL) async -> BundleScan {
            let files = files(at: bundleURL)
            let heldElsewhere = files.isRunLockedElsewhere()
            return BundleScan(url: bundleURL, heldElsewhere: heldElsewhere, survey: await files.survey())
        }
    }

    /// What ``BundleReader/scan(at:)`` found.
    struct BundleScan: Sendable {
        let url: URL
        /// Whether another copy of Kernova held the bundle's run lock when the
        /// scan asked, before its read waited for its grant.
        let heldElsewhere: Bool
        let survey: VMBundleFiles.Survey
        /// The bundle as the library takes it: the VM it is, resting where
        /// its files say, or the row of a bundle a read refuses.
        let outcome: ScannedOrUnreadable

        fileprivate init(url: URL, heldElsewhere: Bool, survey: VMBundleFiles.Survey) {
            self.url = url
            self.heldElsewhere = heldElsewhere
            self.survey = survey
            outcome =
                switch survey {
                case .read(let read):
                    .scanned(
                        ScannedBundle(
                            read: read,
                            rest: .derived(for: read.configuration, layout: VMBundleLayout(bundleURL: url))))
                case .refused(let file, _, let vmID):
                    .unreadable(UnreadableBundle(url: url, file: file, vmID: vmID))
                }
        }
    }

    /// A bundle as ``BundleScan/outcome`` takes it.
    enum ScannedOrUnreadable: Sendable {
        case scanned(ScannedBundle)
        case unreadable(UnreadableBundle)
    }

    var bundleReader: BundleReader {
        BundleReader(storage: storageService)
    }

    /// The order bundles are listed and asked to be read in.
    nonisolated static func bundleNameOrder(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
    }

    /// What a bundle's read was asked for by, which decides what its landing
    /// does beyond membership.
    enum ReadPurpose {
        /// The launch's read of every bundle (``startLibrary()``): a VM it
        /// adopts has its unsettled session settled, and is answered to the
        /// launch when it is marked to start automatically.
        case launch
        /// Any read after it — a reconcile's, or a catch-up's.
        case refresh
    }

    /// One bundle's read for the library: a scan off the main actor
    /// (``BundleReader/scan(at:)``), then its landing on it.
    ///
    /// At most one is under way per bundle (``bundleReads``). A request made
    /// while one is owes the bundle another, which starts as this one lands —
    /// so a bundle whose read waits on another process's write claim costs one
    /// waiting read, however many requests ask.
    @MainActor
    final class BundleRead {
        let url: URL
        let purpose: ReadPurpose
        /// What catching up the VM already built from the bundle publishes
        /// against (``VMActivity/catchUpTicket()``); `nil` when there is none
        /// to catch up.
        let ticket: VMBundle.ReadTicket?
        /// The number of the bundle's directory on its volume
        /// (``VMBundleIdentity/fileNumber``), taken when first asked, with no
        /// read of the bundle's files.
        private(set) lazy var fileNumber: UInt64? = takeFileNumber()
        private let takeFileNumber: () -> UInt64?
        fileprivate var owesAnotherRead = false
        /// Whether the scan has come back, so all that is left is its landing.
        fileprivate(set) var hasScanned = false
        /// The VM this launch read adopted, when the host state it read marks
        /// the VM to start automatically — what ``startLibrary()`` answers.
        fileprivate(set) var adoptedMarkedToStart: UUID?
        /// Ends once this read, and every read it came to owe, has landed or
        /// been dropped — a read stays dropped once a pass no longer lists its
        /// bundle, or its VM leaves the library.
        fileprivate(set) var landed: Task<Void, Never>?

        fileprivate init(
            url: URL, purpose: ReadPurpose, ticket: VMBundle.ReadTicket?,
            fileNumber: @escaping () -> UInt64?
        ) {
            self.url = url
            self.purpose = purpose
            self.ticket = ticket
            takeFileNumber = fileNumber
        }

        /// Waits for ``landed``.
        func land() async {
            await landed?.value
        }
    }

    /// Asks for the bundle at `url` to be read for `purpose`, answering the
    /// read under way for it — this one, or one already asked for, which then
    /// owes another.
    @discardableResult
    private func requestRead(of url: URL, purpose: ReadPurpose) -> BundleRead {
        let key = VMBundleIdentity.nameKey(url)
        if let underWay = bundleReads[key] {
            underWay.owesAnotherRead = true
            return underWay
        }
        let ticket = instances.first { VMBundleIdentity.nameKey($0.bundleURL) == key }?.activity.catchUpTicket()
        let reader = bundleReader
        let storage = storageService
        let read = BundleRead(url: url, purpose: purpose, ticket: ticket) {
            storage.bundleIdentity(at: url)?.fileNumber
        }
        bundleReads[key] = read
        read.landed = Task { [weak self] in
            let scan = await reader.scan(at: url)
            await self?.awaitBoundBundle(of: scan, for: read)
            guard let owed = self?.land(scan, of: read) else { return }
            await owed.land()
        }
        return read
    }

    /// Waits, for `scan` of a bundle holding an identifier no VM has yet,
    /// while the bundle directory that identifier was last bound to
    /// (``AppPreferences/vmBundleFileNumbers``) is listed with its read under
    /// way and not yet scanned — or until the calling task is cancelled.
    ///
    /// So of two bundles holding one identifier, the one bound before stays
    /// the VM whichever read lands first, and a read waits on no bundle but
    /// that one. An identifier never bound goes to the first of its bundles
    /// to land. A wait ends on a scan coming back, never on another wait, so
    /// no two reads wait on each other.
    private func awaitBoundBundle(of scan: BundleScan, for read: BundleRead) async {
        read.hasScanned = true
        resumeReadWaiters()
        guard case .scanned(let scanned) = scan.outcome else { return }
        let id = scanned.read.configuration.id
        guard !instances.contains(where: { $0.id == id }), let fileNumber = preferences.vmBundleFileNumbers[id],
            read.fileNumber != fileNumber
        else { return }
        while !Task.isCancelled, !instances.contains(where: { $0.id == id }),
            bundleReads.values.contains(where: { $0.fileNumber == fileNumber && !$0.hasScanned })
        {
            await nextReadEnds()
        }
    }

    /// Drops the read under way of the bundle at `url`, if any: it says
    /// nothing the library keeps.
    func dropRead(of url: URL) {
        let key = VMBundleIdentity.nameKey(url)
        bundleReads[key]?.landed?.cancel()
        bundleReads[key] = nil
    }

    /// Returns once the next read under way is scanned, lands or is dropped,
    /// or at once with none under way — or once the calling task is
    /// cancelled.
    private func nextReadEnds() async {
        guard !bundleReads.isEmpty else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume()
                } else {
                    readWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.readWaiters.removeValue(forKey: id)?.resume() }
        }
    }

    /// Resumes every ``nextReadEnds()``, as a read has been scanned, landed or
    /// been dropped.
    func resumeReadWaiters() {
        let waiters = readWaiters
        readWaiters = [:]
        for waiter in waiters.values { waiter.resume() }
    }

    /// Settles what `scan` found for `read`, unless the read was dropped
    /// since — answering the read it owes, now under way.
    private func land(_ scan: BundleScan, of read: BundleRead) -> BundleRead? {
        let key = VMBundleIdentity.nameKey(read.url)
        guard bundleReads[key] === read else { return nil }
        bundleReads[key] = nil
        settle(scan, of: read)
        persistAssignedNames()
        reportNewlyUnreadable()
        if read.purpose == .launch { restoreSelection(fallingBackToFirstRow: false) }
        return read.owesAnotherRead ? requestRead(of: read.url, purpose: .refresh) : nil
    }

    /// Makes the library what `scan` found the bundle to be: the VM it holds,
    /// caught up or adopted, or the row of a bundle a read refuses.
    ///
    /// A VM is matched to the bundle by the directory it was built from
    /// (``VMBundle/identity``), never by where the bundle is: a read of a
    /// bundle holding a VM's identifier from any other directory is a
    /// duplicate, which is reported and left out.
    ///
    /// The directory is the one at the read's URL as the landing finds it.
    private func settle(_ scan: BundleScan, of read: BundleRead) {
        let url = scan.url
        // Nothing is at `url` since the read: the next pass finds the bundle
        // wherever it went.
        guard let identity = storageService.bundleIdentity(at: url) else { return }
        // A bundle this copy has taken the run lock of since is a VM, which
        // re-read the bundle as it took the lock.
        if instances.contains(where: { $0.activity.holdsRunLock && $0.bundle.isBundle(identifiedAs: identity) }) {
            return
        }
        switch scan.outcome {
        case .scanned(let scanned):
            if let known = instances.first(where: { $0.id == scanned.read.configuration.id }),
                known.bundle.isBundle(identifiedAs: identity)
            {
                catchUp(known, with: scan, of: read)
                return
            }
            adopt(scanned, identity: identity, heldElsewhere: scan.heldElsewhere, for: read)
        case .unreadable(let bundle):
            // A bundle an arrival is publishing is that arrival's to list,
            // as ``Adoption/publishing(_:)`` leaves a readable one to it.
            if arrivals.contains(where: {
                ($0.stage == .publishing || $0.stage == .withdrawing) && isSameBundle($0.destinationURL, url)
            }) {
                return
            }
            Self.logUnreadable(url, bundle.file, to: logger)
            // A VM already built from the bundle keeps its row, for the reason
            // a reconcile's eviction is keyed on the listing, and takes what
            // the read found of every file.
            if let instance = instances.first(where: { $0.bundle.isBundle(identifiedAs: identity) }) {
                catchUp(instance, with: scan, of: read)
                return
            }
            recordUnreadable([bundle.file], under: url)
            changeEntries { entries in
                setBundleRow(.unreadable(UnreadableVM(bundle)), in: &entries)
                sort(&entries)
            }
        }
    }

    /// Catches `instance` up with `scan`, a read of its bundle, when the read
    /// was asked for with the VM at rest
    /// (``VMActivity/catchUp(with:heldElsewhere:takenAt:)``).
    private func catchUp(_ instance: VMInstance, with scan: BundleScan, of read: BundleRead) {
        guard let ticket = read.ticket,
            let unreadable = instance.activity.catchUp(
                with: scan.survey, heldElsewhere: scan.heldElsewhere, takenAt: ticket)
        else { return }
        recordUnreadable(unreadable, under: instance.bundleURL)
    }

    /// Adopts `scanned`, which `read` found, in place of whatever row its
    /// bundle had while it was no VM — or with no row, when another bundle
    /// already holds its identifier or an arrival is publishing it.
    ///
    /// A VM a launch read adopts has the session a copy of Kernova died under
    /// settled in the step that adopts it, before anything can act on the VM
    /// (``VMActivity/settleUnsettledSessionAtLaunch()``), and is answered to
    /// the launch when the host state read marks it to start automatically.
    private func adopt(
        _ scanned: ScannedBundle, identity: VMBundleIdentity, heldElsewhere: Bool, for read: BundleRead
    ) {
        let (adoption, left) = changeEntries { entries in
            let adoption = adopt(scanned, identity: identity, into: &entries)
            let left = removeBundleRow(of: scanned.url, from: &entries)
            sort(&entries)
            return (adoption, left)
        }
        handOffSelection(from: left)
        guard case .adopted(let instance) = adoption else { return }
        instance.activity.recordOtherCopyHold(heldElsewhere: heldElsewhere)
        macAddresses.logDuplicateMACAddressHolders()
        switch read.purpose {
        case .launch:
            // A session a copy of Kernova died under was never settled, and
            // taking the lock is what shows no copy runs it now.
            if scanned.read.hostState.hasUnsettledSession { instance.activity.settleUnsettledSessionAtLaunch() }
            if scanned.read.hostState.startsAutomaticallyOnLaunch { read.adoptedMarkedToStart = instance.id }
        case .refresh:
            logger.log(.info, "Discovered VM '\(instance.name, privacy: .public)' on disk — added to library")
        }
    }

    /// Logs to `logger` what kept the bundle at `url` out, coding path and all.
    nonisolated private static func logUnreadable(
        _ url: URL, _ file: UnreadableConfigFile, to logger: KernovaLogger
    ) {
        logger.log(
            .error,
            "Failed to load VM from \(url.lastPathComponent, privacy: .public): \(file.fileName, privacy: .public) \(String(describing: file.problems), privacy: .public)"
        )
    }

    // MARK: - Load

    #if DEBUG
    /// ``startLibrary()``'s load without the watcher, answering as it does.
    @discardableResult
    func loadVMs() async -> Set<UUID> {
        await beginLoad()?.value ?? []
    }
    #endif

    /// Lists the VMs directory off the main actor, gives each bundle nothing
    /// lists yet a ``PendingBundle`` row, and asks for every bundle's read —
    /// answering the task that ends once every one of those reads has landed,
    /// with what ``startLibrary()`` answers, or `nil` when the listing failed,
    /// which is reported.
    ///
    /// The library counts as loaded (``hasLoadedLibrary``) once the rows are
    /// in place, whatever the reads wait on. The named networks' and
    /// organization's files are reported as the library last read them.
    private func beginLoad() async -> Task<Set<UUID>, Never>? {
        unreadableReports = UnreadableFileReports()
        reportedDuplicateBundles.removeAll()
        if let savedOrder = preferences.vmOrder {
            customOrder = savedOrder
            logger.log(.debug, "Loaded custom VM order: \(self.customOrder.count, privacy: .public) UUID(s)")
        } else {
            logger.log(.debug, "No custom VM order found — using default createdAt sort")
        }
        let storage = storageService
        let listed: [URL]
        do {
            listed = try await Task.detached(priority: .userInitiated) { try storage.listVMBundles() }.value
                .sorted(by: Self.bundleNameOrder)
        } catch {
            logger.log(.error, "Failed to load VM library: \(error.localizedDescription, privacy: .public)")
            presentError(error, failing: .readLibrary, about: .library)
            hasLoadedLibrary = true
            return nil
        }
        let reads = listed.map { requestRead(of: $0, purpose: .launch) }
        changeEntries { entries in
            for url in listed { addPendingRow(for: url, to: &entries) }
            sort(&entries)
        }
        recordUnreadableLibraryFiles()
        reportNewlyUnreadable()
        restoreSelection(fallingBackToFirstRow: false)
        hasLoadedLibrary = true
        logger.log(.notice, "Listed \(listed.count, privacy: .public) VM bundle(s)")
        return Task { [weak self] in
            for read in reads { await read.land() }
            self?.finishLoad()
            return Set(reads.compactMap(\.adoptedMarkedToStart))
        }
    }

    /// Selects the first row when nothing is selected, once every launch
    /// read has landed: until then, the row last selected may still be one
    /// of theirs. Then forgets the bundle directory of each identifier no
    /// listed bundle holds (``AppPreferences/vmBundleFileNumbers``).
    private func finishLoad() {
        restoreSelection(fallingBackToFirstRow: true)
        let held = Set(instances.map(\.id) + entries.compactMap { $0.unreadable?.vmID })
        let recorded = preferences.vmBundleFileNumbers
        if recorded.keys.contains(where: { !held.contains($0) }) {
            preferences.vmBundleFileNumbers = recorded.filter { held.contains($0.key) }
        }
        logger.log(.notice, "Loaded \(self.instances.count, privacy: .public) VMs")
    }

    // MARK: - Rows of Bundles That Are No VM

    /// Adds a ``PendingBundle`` row for the bundle at `url` unless a row
    /// already lists it: a VM built from it, an arrival publishing it, the row
    /// of a bundle a read refuses or one being read — or none, for a bundle
    /// reported as another's duplicate.
    private func addPendingRow(for url: URL, to entries: inout [LibraryEntry]) {
        let rowID = LibraryEntry.bundleRowID(for: url)
        guard !reportedDuplicateBundles.contains(url.deletingPathExtension().lastPathComponent),
            !entries.contains(where: { entry in
                switch entry {
                case .vm(let instance): VMBundleIdentity.nameKey(instance.bundleURL) == VMBundleIdentity.nameKey(url)
                case .arriving(let arrival): isSameBundle(arrival.destinationURL, url)
                case .unreadable, .pending: entry.id == rowID
                case .pendingImport: false
                }
            })
        else { return }
        entries.append(.pending(PendingBundle(url: url)))
    }

    /// Puts `row` — a bundle that is no VM — in place of the row its bundle
    /// has, or adds it; a row the same as the one in place changes nothing.
    private func setBundleRow(_ row: LibraryEntry, in entries: inout [LibraryEntry]) {
        guard let index = entries.firstIndex(where: { $0.id == row.id }) else {
            entries.append(row)
            return
        }
        if let old = entries[index].unreadable, let new = row.unreadable,
            old.file == new.file, old.bundleURL == new.bundleURL, old.vmID == new.vmID
        {
            return
        }
        entries[index] = row
    }

    /// Removes the row the bundle at `url` has while it is no VM, answering
    /// it as a row that left (``handOffSelection(from:)``).
    private func removeBundleRow(of url: URL, from entries: inout [LibraryEntry]) -> [LibraryEntry] {
        let rowID = LibraryEntry.bundleRowID(for: url)
        let left = entries.filter { $0.id == rowID }
        entries.removeAll { $0.id == rowID }
        return left
    }

    // MARK: - Directory Watcher

    private func startDirectoryWatcher() {
        let vmsDir: URL
        do {
            vmsDir = try storageService.vmsDirectory
        } catch {
            logger.log(
                .warning,
                "Could not resolve VMs directory for file system watcher: \(error.localizedDescription, privacy: .public)"
            )
            return
        }

        let watcher = VMDirectoryWatcher(appActivation: appActivation) { [weak self] in
            self?.reconcileWithDisk()
        }
        watcher.start(directory: vmsDir)
        directoryWatcher = watcher
    }

    // MARK: - Reconcile

    /// What one ``reconcileWithDisk()`` set going.
    struct ReconcilePass {
        /// The read of each listed bundle this copy does not hold.
        let reads: [BundleRead]

        /// Waits until every read has landed.
        func settled() async {
            for read in reads { await read.land() }
        }
    }

    /// Brings the library in step with the bundles listed on disk.
    ///
    /// What the listing alone decides is done at once. Each VM follows the
    /// directory it was built from (``VMBundle/identity``) to wherever the
    /// listing finds it — a rename, or a move within the volume — and a VM
    /// whose directory the listing lacks leaves the library once nothing
    /// holds it. A row of a bundle that is no VM whose bundle is no longer
    /// listed leaves, and a listed bundle nothing lists gets a
    /// ``PendingBundle`` row.
    ///
    /// Then every listed bundle this copy does not hold is read
    /// (``requestRead(of:purpose:)``), and its landing adopts it, catches up
    /// the VM built from it, or lists it as a bundle a read refuses.
    ///
    /// The listing admits a bundle once its `config.json` exists, so a bundle
    /// another process is still writing into the VMs directory is listed, and
    /// read once that process's write claim on it ends. Kernova's own creates,
    /// clones and imports write under the hidden staging directory, which the
    /// listing never admits.
    @discardableResult
    func reconcileWithDisk() -> ReconcilePass {
        logger.log(.debug, "reconcileWithDisk: starting")
        let diskBundles: [URL]
        do {
            diskBundles = try storageService.listVMBundles().sorted(by: Self.bundleNameOrder)
        } catch {
            logger.log(
                .error, "Directory reconciliation failed: \(error.localizedDescription, privacy: .public)")
            presentError(error, failing: .readLibrary, about: .library)
            return ReconcilePass(reads: [])
        }
        // Keyed on the directories listed rather than on what was read, so a
        // bundle whose configuration is momentarily unreadable keeps its VM.
        let listed = Dictionary(
            diskBundles.compactMap { url in storageService.bundleIdentity(at: url).map { ($0, url) } },
            uniquingKeysWith: { first, _ in first })
        let vanished = followBundles(listedAt: listed)
        // Before the reads are asked for, so the read of whatever bundle now
        // sits where a vanished VM's was is not dropped with it.
        evict(vanished)
        // A read of a bundle no longer listed says nothing the library keeps.
        let listedKeys = Set(diskBundles.map(VMBundleIdentity.nameKey))
        for key in bundleReads.keys where !listedKeys.contains(key) {
            bundleReads[key]?.landed?.cancel()
            bundleReads[key] = nil
        }
        // A bundle this copy holds is a VM already, and no other copy writes
        // it, so it is not read.
        let reads = diskBundles.compactMap { bundleURL -> BundleRead? in
            let key = VMBundleIdentity.nameKey(bundleURL)
            if instances.contains(where: {
                $0.activity.holdsRunLock && VMBundleIdentity.nameKey($0.bundleURL) == key
            }) {
                return nil
            }
            return requestRead(of: bundleURL, purpose: .refresh)
        }

        let listedIdentities = Set(listed.keys)
        var changed = entries
        var left: [LibraryEntry] = []
        for entry in entries {
            guard let rowURL = entry.bundleRowURL,
                !(storageService.bundleIdentity(at: rowURL).map(listedIdentities.contains) ?? false)
            else { continue }
            changed.removeAll { $0.id == entry.id }
            left.append(entry)
        }
        let rowCount = changed.count
        for bundleURL in diskBundles { addPendingRow(for: bundleURL, to: &changed) }
        if !left.isEmpty || changed.count != rowCount {
            changeEntries { entries in
                entries = changed
                sort(&entries)
            }
            handOffSelection(from: left)
            persistOrder()
        }

        // Forget what was reported of bundles no longer on disk, so a new
        // bundle at the same place is not silently suppressed.
        unreadableReports.forgetAll(
            outside: diskBundles + [networks.file?.url, organization.file?.url].compactMap { $0 })
        reportedDuplicateBundles.formIntersection(diskBundles.map { $0.deletingPathExtension().lastPathComponent })

        // The library's own files, which the watcher behind this pass does not
        // see change.
        networks.reload()
        organization.reload()
        recordUnreadableLibraryFiles()
        persistAssignedNames()
        reportNewlyUnreadable()

        logger.log(
            .debug,
            "reconcileWithDisk: listed \(diskBundles.count, privacy: .public) bundle(s), reading \(reads.count, privacy: .public)"
        )
        return ReconcilePass(reads: reads)
    }

    /// Follows each VM's bundle to where `listed` — the listing's bundles, by
    /// directory — finds it, answering the VMs whose directory it lacks.
    private func followBundles(listedAt listed: [VMBundleIdentity: URL]) -> [VMInstance] {
        instances.filter { instance in
            guard let identity = instance.bundle.identity, let url = listed[identity] else { return true }
            if FileIdentity.spelling(url) != FileIdentity.spelling(instance.bundleURL) {
                logger.log(
                    .notice,
                    "'\(instance.name, privacy: .public)' moved to \(url.lastPathComponent, privacy: .public) — following its bundle there"
                )
                instance.bundle.relocate(to: url)
            }
            return false
        }
    }

    /// Evicts each of `vanished`, VMs whose bundle the listing lacks, that is
    /// at rest. One not at rest keeps its row until it rests, when the pass
    /// its run lock's release asks for evicts it; nothing writes into a
    /// bundle at its path meanwhile (``VMBundle/isAtItsPath``).
    private func evict(_ vanished: [VMInstance]) {
        let evicted = vanished.filter { instance in
            guard (try? instance.activity.remove()) != nil else {
                reportBundleLeft(instance)
                return false
            }
            logger.log(.info, "VM '\(instance.name, privacy: .public)' no longer on disk — removed from library")
            return true
        }
        guard !evicted.isEmpty else { return }
        changeEntries { entries in
            entries.removeAll { entry in evicted.contains { $0 === entry.vm } }
        }
        forget(evicted)
        persistOrder()
        macAddresses.logDuplicateMACAddressHolders()
    }

    /// Tells the user, once per VM, that the directory `instance` — a VM with
    /// a live guest, which the listing lacks — was read from is no longer at
    /// its bundle path, and what that leaves the VM able to do.
    ///
    /// Says nothing of a VM whose directory is still at its path, which a
    /// listing leaves out while its `config.json` is missing, nor of one with
    /// no live guest, which an operation holds and which leaves the library
    /// once the operation ends.
    private func reportBundleLeft(_ instance: VMInstance) {
        guard instance.activity.hasLiveVirtualMachine, !instance.bundle.isAtItsPath,
            reportedBundlesLeft.insert(instance.id).inserted
        else { return }
        logger.log(
            .error,
            "The bundle '\(instance.name, privacy: .public)' was read from is no longer at \(instance.bundleURL.lastPathComponent, privacy: .public) while its guest is live — writing nothing more there"
        )
        surfaceNotice(
            "The bundle Kernova read \u{201C}\(instance.name)\u{201D} from is no longer at "
                + "\u{201C}\(instance.bundleURL.lastPathComponent)\u{201D} in the VMs folder. "
                + "\u{201C}\(instance.name)\u{201D} stays as it is, but Kernova writes nothing to whatever is at "
                + "that path now, so it can\u{2019}t be suspended, changed or snapshotted. Once it stops, it "
                + "leaves the library.",
            title: "\u{201C}\(instance.name)\u{201D}\u{2019}s Bundle Is No Longer Where It Was", about: .vm(instance))
    }

    // MARK: - Arrivals

    /// Registers the row for a create, clone or import and starts writing its
    /// bundle, answering the arrival whose ``VMArrival/settled`` carries the
    /// outcome.
    ///
    /// Synchronous up to the registration, so a batch of arrivals each sees the
    /// ones before it. `write` receives `staged` and must write *only* there:
    /// the tree becomes a bundle at one instant — the publication rename — so
    /// an abnormal exit at any point before it leaves nothing to adopt, and the
    /// launch reclaim discards it.
    ///
    /// `whenAdopted` answers the follow-ups the VM the arrival becomes owes,
    /// which its adoption step follows — so the first request decided against
    /// the new VM is theirs. `awaited` is ``VMArrival/isAwaited``.
    func beginArrival(
        kind: VMArrival.Kind, configuration: VMConfiguration, destination: URL,
        staged: VMStagedBundle, source: VMArrival.Source?, starting: VMArrival.Starting = VMArrival.Starting(),
        awaited: Bool,
        write: @escaping (VMStagedBundle) async throws -> Void,
        whenAdopted: (@MainActor (VMInstance) -> [VMFollowUp])? = nil
    ) -> VMArrival {
        let arrival = VMArrival(
            id: configuration.id, kind: kind, configuration: configuration,
            destinationURL: destination, staged: staged, source: source, starting: starting,
            isAwaited: awaited
        ) { [weak self] arrival in
            guard let self else { throw CancellationError() }
            return try await self.settle(arrival, writtenBy: write, whenAdopted: whenAdopted)
        }
        register(arrival)
        return arrival
    }

    /// Runs `arrival` to its outcome and removes its row, handing a failure to
    /// ``onArrivalFailed`` first.
    private func settle(
        _ arrival: VMArrival, writtenBy write: (VMStagedBundle) async throws -> Void,
        whenAdopted: (@MainActor (VMInstance) -> [VMFollowUp])?
    ) async throws -> VMInstance {
        do {
            let instance = try await publish(
                arrival, writtenBy: write, whenAdopted: whenAdopted)
            removeArrival(arrival)
            return instance
        } catch {
            onArrivalFailed?(arrival, error)
            removeArrival(arrival)
            throw error
        }
    }

    /// Writes, validates, publishes and adopts `arrival`'s bundle.
    ///
    /// ``VMArrival/beginPublishing()`` is the last point a cancel stops the
    /// write; up to it, every exit discards the staged tree outright — it is
    /// app-internal, and its source still exists. The VM is built from what
    /// disk holds after the rename, not what the staged tree held before it.
    /// A published bundle that read refuses — one whose `config.json` or
    /// manifest has only problems with repairs, which an import copies as
    /// they are — takes the arrival's row as the library's row for it, and
    /// ``ArrivalError/unreadable(_:)`` is thrown. A cancel taken during the
    /// rename is decided in the same main-actor step as the adoption: the
    /// published bundle goes to the Trash before the arrival settles, so
    /// nothing that follows the arrival ever receives its VM.
    ///
    /// Every outcome a cancel produced is thrown as `CancellationError`. The
    /// VM the arrival became follows what `whenAdopted` answers in the step
    /// that adopts it.
    private func publish(
        _ arrival: VMArrival, writtenBy write: (VMStagedBundle) async throws -> Void,
        whenAdopted: (@MainActor (VMInstance) -> [VMFollowUp])?
    ) async throws -> VMInstance {
        let storage = storageService
        let reader = bundleReader
        let staged = arrival.staged.url
        do {
            try await write(arrival.staged)
            try Task.checkCancellation()
            // Read before publication as an import reads its source, so a
            // written tree holding a core file with a problem no repair makes
            // never becomes a bundle.
            _ = try await reader.files(at: staged).readAdmission()
            guard arrival.beginPublishing() else { throw CancellationError() }
        } catch {
            await discardStagedTree(at: staged)
            throw arrival.isCancelling ? CancellationError() : error
        }
        let destination = arrival.destinationURL
        do {
            try await Task.detached { try storage.publishBundle(from: staged, to: destination) }
                .value
        } catch {
            await discardStagedTree(at: staged)
            throw arrival.isCancelling ? CancellationError() : error
        }
        logger.log(
            .notice,
            "\(arrival.kind.displayNoun, privacy: .public) of '\(arrival.name, privacy: .public)' published at \(destination.lastPathComponent, privacy: .public)"
        )
        let published = await reader.scan(at: destination).outcome
        let identity = storageService.bundleIdentity(at: destination)
        guard arrival.finishPublishing() else { try await withdraw(arrival, read: published, identity: identity) }
        switch published {
        case .unreadable(let bundle):
            logger.log(
                .error,
                "\(arrival.kind.displayNoun, privacy: .public) of '\(arrival.name, privacy: .public)' is in the library as a bundle it can't read: \(bundle.file.fileName, privacy: .public) \(String(describing: bundle.file.problems), privacy: .public)"
            )
            admitUnreadable(bundle, publishedBy: arrival)
            throw ArrivalError.unreadable(bundle.file)
        case .scanned(let scanned):
            switch changeEntries({ adopt(scanned, identity: identity, publishing: arrival, into: &$0) }) {
            case .adopted(let instance), .alreadyAdopted(let instance):
                macAddresses.logDuplicateMACAddressHolders()
                for followUp in whenAdopted?(instance) ?? [] { instance.activity.follow(followUp) }
                persistAssignedNames()
                return instance
            case .publishing, .duplicate:
                throw ArrivalError.identifierInUse(name: arrival.name)
            }
        }
    }

    /// Moves the bundle an arrival published after its cancel to the Trash,
    /// throwing the cancel.
    ///
    /// A bundle the Trash turns down stays where it was published, so it is
    /// adopted as the VM it now is — or listed as the bundle a read refuses
    /// that it is — and the refusal is thrown in place of the cancel.
    private func withdraw(
        _ arrival: VMArrival, read published: ScannedOrUnreadable, identity: VMBundleIdentity?
    ) async throws -> Never {
        let storage = storageService
        let destination = arrival.destinationURL
        do {
            try await Task.detached { try storage.deleteVMBundle(at: destination) }.value
        } catch {
            logger.log(
                .error,
                "Could not move the cancelled \(arrival.kind.displayNoun.lowercased(), privacy: .public) of '\(arrival.name, privacy: .public)' to the Trash: \(error.localizedDescription, privacy: .public)"
            )
            switch published {
            case .scanned(let bundle):
                _ = changeEntries { adopt(bundle, identity: identity, publishing: arrival, into: &$0) }
            case .unreadable(let bundle): admitUnreadable(bundle, publishedBy: arrival)
            }
            throw ArrivalError.withdrawalFailed(
                name: arrival.name, reason: error.localizedDescription)
        }
        logger.log(
            .notice,
            "\(arrival.kind.displayNoun, privacy: .public) of '\(arrival.name, privacy: .public)' cancelled during its publication — moved to the Trash"
        )
        throw CancellationError()
    }

    /// Why a published arrival became no VM, or a cancelled one did.
    enum ArrivalError: LocalizedError {
        /// Another bundle took the arrival's identifier while it was written.
        case identifierInUse(name: String)
        /// A cancel taken during the rename could not move the published
        /// bundle to the Trash, so it stays in the library.
        case withdrawalFailed(name: String, reason: String)
        /// The published bundle is in the library as the row of a bundle a
        /// read refuses for this file, which the check the library asked for
        /// reports (``VMArrival/isReportedByTheCheck(_:)``).
        case unreadable(UnreadableConfigFile)

        var errorDescription: String? {
            switch self {
            case .unreadable(let file):
                file.inLibraryNotice(name: file.owner.title)
            case .identifierInUse(let name):
                "Another virtual machine with the identifier of \u{201C}\(name)\u{201D} is already in the library."
            case .withdrawalFailed(let name, let reason):
                "\u{201C}\(name)\u{201D} was already in the library when the cancel took effect, and it couldn\u{2019}t be moved to the Trash: \(reason)"
            }
        }
    }

    /// Removes a staged tree off the main actor, logging a removal that fails —
    /// the next launch's reclaim retries it, and the listing never admits it.
    private func discardStagedTree(at url: URL) async {
        let storage = storageService
        do {
            try await Task.detached { try storage.discardStagedBundle(at: url) }.value
        } catch {
            logger.log(
                .warning,
                "Could not discard the staged bundle at \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// A collision-free destination bundle URL under `vmsDir` for a bundle named like `sourceURL`.
    ///
    /// Taken names are the union of on-disk `.kernova` bundles in `vmsDir` AND
    /// the destinations of every row in the library there: an arrival's copy
    /// hasn't published yet, so a disk listing alone can't see it. The
    /// destination does not exist yet, so it has no file identity: names are
    /// matched as ``VMBundleIdentity/nameKey(_:)`` folds them.
    func reserveDestination(for sourceURL: URL, in vmsDir: URL) -> URL {
        let onDiskStems =
            (try? FileManager.default.contentsOfDirectory(
                at: vmsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))?
            .filter { VMStorageService.isBundleURL($0) }
            .map { $0.deletingPathExtension().lastPathComponent } ?? []
        let vmsDirKey = VMBundleIdentity.nameKey(vmsDir)
        let inFlightStems = entries.compactMap { entry -> String? in
            let url: URL
            switch entry {
            case .vm(let instance): url = instance.bundleURL
            case .arriving(let arrival): url = arrival.destinationURL
            case .unreadable(let bundle): url = bundle.bundleURL
            case .pending(let bundle): url = bundle.bundleURL
            case .pendingImport: return nil
            }
            guard VMBundleIdentity.nameKey(url.deletingLastPathComponent()) == vmsDirKey else {
                return nil
            }
            return url.deletingPathExtension().lastPathComponent
        }
        let name = NameRule.firstAvailable(
            sourceURL.deletingPathExtension().lastPathComponent, among: onDiskStems + inFlightStems)
        return vmsDir.appendingPathComponent(
            "\(name).\(VMBundleFormat.fileExtension)", isDirectory: true)
    }

    /// Stops every arrival still short of publication and discards the tree it
    /// has written so far, for a quit that cannot wait for the copies to settle.
    ///
    /// An arrival already publishing is left alone: its tree is complete on
    /// either side of the rename, so the next launch reclaims it from the
    /// staging directory or adopts it from the VMs directory. Best effort:
    /// `FileManager.copyItem` isn't interruptible, so a copy already in flight
    /// can keep writing into the staged path after the discard, and the next
    /// launch's reclaim removes whatever it left.
    ///
    /// The discard is synchronous — the process ends immediately after, so a
    /// detached removal would never run.
    func abandonArrivalsForTermination() {
        for arrival in arrivals where arrival.stage == .writing || arrival.stage == .cancelling {
            _ = arrival.requestCancel()
            logger.log(
                .notice,
                "Terminating: abandoning \(arrival.kind.displayNoun, privacy: .public) of '\(arrival.name, privacy: .public)'"
            )
            do {
                try storageService.discardStagedBundle(at: arrival.staged.url)
            } catch {
                logger.log(
                    .warning,
                    "Failed to discard the staged bundle for '\(arrival.name, privacy: .public)' during termination: \(error.localizedDescription, privacy: .public)"
                )
            }
            removeArrival(arrival)
        }
    }
}
