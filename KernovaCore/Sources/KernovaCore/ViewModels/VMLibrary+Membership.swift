import Foundation
import KernovaCommandModel
import KernovaKit
import KernovaLogging

/// How bundles on disk become library membership: the library read, the
/// directory-watched reconcile, and the arrival pipeline that publishes a
/// create, clone or import. Every path ends in ``VMLibrary/adopt(_:publishing:into:)``.
///
/// The launch and every reconcile read a bundle through one path: a read of
/// its own off the main actor (``requestRead(of:purpose:)``), settled on the
/// main actor as it lands. A read waits as long as another process's write
/// claim on its bundle lasts, and holds back nothing but that bundle's row.
extension VMLibrary {
    /// Fills the library from disk, then keeps it in step with the VMs
    /// directory as ``VMDirectoryWatcher`` triggers.
    ///
    /// Called once, from `applicationWillFinishLaunching`. Not part of `init`:
    /// everything the initializer does runs before `NSApplication.run()`, so a
    /// library read there sits between process start and the first window. The
    /// watcher starts once every listed bundle's read is asked for, so a
    /// reconcile it triggers joins those reads rather than waiting on them.
    ///
    /// Answers what ``loadVMs()`` answers.
    @discardableResult
    func startLibrary() async -> Set<UUID> {
        storageService.reclaimStagedBundles()
        await reclaimInterruptedWork()
        let reads = await beginLoad()
        startDirectoryWatcher()
        return await finishLoad(reads)
    }

    /// Catches the named networks, the smart groups, and every VM at rest, up
    /// with what another copy of Kernova holds and wrote
    /// (``VMActivity/refreshFromBundle()``), for a request that answers about
    /// every VM.
    ///
    /// Reads each bundle on the main actor, so a VM whose bundle another
    /// process's write claim holds keeps the request — and the main actor —
    /// waiting until the claim ends.
    ///
    /// Run on events, never on a timer: an `flock` raises no file-system event
    /// to watch, so a mark stays what the last of these found.
    ///
    /// With `reportingUnreadable` false, a file the read finds unreadable is
    /// recorded for the next report to name, and nothing comes on screen now.
    ///
    /// A VM whose hold has ended stores the name it goes by from here on
    /// (``persistAssignedNames()``).
    func refreshFromOtherCopies(reportingUnreadable: Bool = true) {
        networks.reload()
        organization.reload()
        recordUnreadableLibraryFiles()
        for instance in instances {
            refreshFromOtherCopies(of: instance)
        }
        persistAssignedNames()
        if reportingUnreadable { reportNewlyUnreadable() }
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

    /// Catches `instance` alone up with what another copy of Kernova holds and
    /// wrote, recording a file it finds unreadable for the next report to name
    /// and reading no library file.
    func refreshFromOtherCopies(of instance: VMInstance) {
        // A bundle this copy holds is not re-read, and records nothing until
        // the hold ends (``recordUnreadableFiles(of:)``).
        guard let unreadable = instance.activity.refreshFromBundle() else { return }
        recordUnreadable(unreadable, under: instance.bundleURL)
    }

    /// Records every file of `instance`'s bundle a read refuses, read for
    /// that alone (``VMBundle/rereadUnreadableFiles()``) — the list its
    /// re-read from the bundle (``VMActivity/refreshFromBundle()``)
    /// publishes too, so a bundle is reported from one source whichever read
    /// takes it.
    func recordUnreadableFiles(of instance: VMInstance) {
        recordUnreadable(instance.bundle.rereadUnreadableFiles(), under: instance.bundleURL)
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
        /// Kernova holds it, asked first — the order
        /// ``VMActivity/refreshFromBundle()`` asks and reads in — then every
        /// state file, in a read that holds no thread while it waits
        /// (``VMBundleFiles/survey()``).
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
        /// scan asked, just before reading it.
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
                            phase: .atRest(for: read.configuration, layout: VMBundleLayout(bundleURL: url))))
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

    /// The order bundles are listed and asked to be read in, which decides
    /// which of two bundles holding one identifier the launch builds the VM
    /// from (``adopt(_:publishing:byNameOrder:into:)``).
    nonisolated static func bundleNameOrder(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
    }

    /// What a bundle's read was asked for by, which decides what its landing
    /// does beyond membership.
    enum ReadPurpose {
        /// The launch's read of every bundle (``startLibrary()``).
        case launch
        /// A reconcile's (``reconcileWithDisk()``).
        case reconcile
    }

    /// One bundle's read for the library: a scan off the main actor
    /// (``BundleReader/scan(at:)``), then its landing on it.
    ///
    /// At most one is under way per bundle (``bundleReads``). A pass that asks
    /// while one is owes the bundle another, which starts as this one lands —
    /// so a bundle whose read waits on another process's write claim costs one
    /// waiting read, however many passes ask.
    @MainActor
    final class BundleRead {
        let url: URL
        let purpose: ReadPurpose
        /// What catching up the VM already built from the bundle publishes
        /// against (``VMActivity/catchUpTicket()``); `nil` when there is none
        /// to catch up.
        let ticket: VMBundle.ReadTicket?
        fileprivate var owesAnotherRead = false
        /// Ends once this read, and every read it came to owe, has landed or
        /// been dropped — a read stays dropped once a pass no longer lists its
        /// bundle.
        fileprivate(set) var landed: Task<Void, Never>?

        fileprivate init(url: URL, purpose: ReadPurpose, ticket: VMBundle.ReadTicket?) {
            self.url = url
            self.purpose = purpose
            self.ticket = ticket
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
        let ticket = instances.first { isSameBundle($0.bundleURL, url) }?.activity.catchUpTicket()
        let read = BundleRead(url: url, purpose: purpose, ticket: ticket)
        bundleReads[key] = read
        let reader = bundleReader
        read.landed = Task { [weak self] in
            let scan = await reader.scan(at: url)
            guard let owed = self?.land(scan, of: read) else { return }
            await owed.land()
        }
        return read
    }

    /// Settles what `scan` found for `read`, unless a pass dropped the read
    /// since — answering the read it owes, now under way.
    private func land(_ scan: BundleScan, of read: BundleRead) -> BundleRead? {
        let key = VMBundleIdentity.nameKey(read.url)
        guard bundleReads[key] === read else { return nil }
        bundleReads[key] = nil
        settle(scan, of: read)
        persistAssignedNames()
        reportNewlyUnreadable()
        if read.purpose == .launch { restoreSelection(fallingBackToFirstRow: false) }
        return read.owesAnotherRead ? requestRead(of: read.url, purpose: .reconcile) : nil
    }

    /// Makes the library what `scan` found the bundle to be: the VM it holds,
    /// caught up or adopted, or the row of a bundle a read refuses.
    private func settle(_ scan: BundleScan, of read: BundleRead) {
        let url = scan.url
        // A bundle this copy has taken the run lock of since is a VM, which
        // re-read the bundle as it took the lock.
        if instances.contains(where: { $0.activity.holdsRunLock && isSameBundle($0.bundleURL, url) }) {
            return
        }
        switch scan.outcome {
        case .scanned(let scanned):
            if let known = instances.first(where: { $0.id == scanned.read.configuration.id }),
                FileIdentity.spelling(known.bundleURL) == FileIdentity.spelling(url)
            {
                catchUp(known, with: scan, of: read)
                return
            }
            adopt(scanned, heldElsewhere: scan.heldElsewhere, purpose: read.purpose)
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
            if let instance = instances.first(where: { isSameBundle($0.bundleURL, url) }) {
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

    /// Adopts `scanned` in place of whatever row its bundle had while it was
    /// no VM — or with no row, when another bundle already holds its
    /// identifier or an arrival is publishing it.
    private func adopt(_ scanned: ScannedBundle, heldElsewhere: Bool, purpose: ReadPurpose) {
        let (adoption, left) = changeEntries { entries in
            let adoption = adopt(scanned, byNameOrder: purpose == .launch, into: &entries)
            let left = removeBundleRow(of: scanned.url, from: &entries)
            sort(&entries)
            return (adoption, left)
        }
        handOffSelection(from: left)
        switch adoption {
        case .adopted(let instance):
            instance.activity.recordOtherCopyHold(heldElsewhere: heldElsewhere)
            macAddresses.logDuplicateMACAddressHolders()
            switch purpose {
            case .launch:
                launchAdopted.insert(instance.id)
            case .reconcile:
                logger.log(
                    .info, "Discovered VM '\(instance.name, privacy: .public)' on disk — added to library")
            }
        case .rebound(let instance):
            instance.activity.recordOtherCopyHold(heldElsewhere: heldElsewhere)
            macAddresses.logDuplicateMACAddressHolders()
        case .alreadyAdopted, .publishing, .duplicate:
            break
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

    /// Adopts every bundle on disk into the library: ``startLibrary()``'s
    /// load, without the watcher.
    ///
    /// Answers the VMs it adopted whose host state the launch read marked to
    /// start automatically (``VMHostState/startsAutomaticallyOnLaunch``).
    @discardableResult
    func loadVMs() async -> Set<UUID> {
        await finishLoad(await beginLoad())
    }

    /// Lists the VMs directory off the main actor, gives each bundle nothing
    /// lists yet a ``PendingBundle`` row, and asks for every bundle's read —
    /// answering those reads, or `nil` when the listing failed, which is
    /// reported.
    ///
    /// The launch is the one pass that reads every bundle at once: each VM it
    /// adopts is marked held when another copy held it, and the named
    /// networks' and organization's files are reported as the library last
    /// read them.
    private func beginLoad() async -> [BundleRead]? {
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
            presentError(error, about: .library)
            return nil
        }
        launchAdopted = []
        let reads = listed.map { requestRead(of: $0, purpose: .launch) }
        changeEntries { entries in
            for url in listed { addPendingRow(for: url, to: &entries) }
            sort(&entries)
        }
        recordUnreadableLibraryFiles()
        reportNewlyUnreadable()
        return reads
    }

    /// Waits for `reads` to land, each settling its own bundle as it does,
    /// then settles each session it found ended unsettled
    /// (``VMActivity/settleUnsettledSessionAtLaunch()``) and selects the first
    /// row when nothing was selected — answering the VMs it adopted that are
    /// marked to start automatically.
    ///
    /// Settled once every read has landed, so no session is settled in a
    /// bundle a duplicate earlier by name then takes the VM from.
    ///
    /// Whatever the read returns, it is over: a listing that failed answers
    /// "no VMs" too, and UI must not go on waiting for a load that finished.
    private func finishLoad(_ reads: [BundleRead]?) async -> Set<UUID> {
        for read in reads ?? [] { await read.land() }
        hasLoadedLibrary = true
        guard reads != nil else { return [] }
        let adopted = instances.filter { launchAdopted.contains($0.id) }
        let marked = Set(adopted.filter(\.hostState.startsAutomaticallyOnLaunch).map(\.id))
        // A session a copy of Kernova died under was never settled, and taking
        // the lock is what shows no copy runs it now.
        for instance in adopted where instance.hostState.hasUnsettledSession {
            instance.activity.settleUnsettledSessionAtLaunch()
        }
        persistAssignedNames()
        restoreSelection(fallingBackToFirstRow: true)
        logger.log(.notice, "Loaded \(self.instances.count, privacy: .public) VMs")
        return marked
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
                case .vm(let instance): isSameBundle(instance.bundleURL, url)
                case .arriving(let arrival): isSameBundle(arrival.destinationURL, url)
                case .unreadable, .pending: entry.id == rowID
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
        /// The eviction that waits on some of `reads`, when the pass deferred
        /// one.
        fileprivate let eviction: Task<Void, Never>?

        /// Waits until every read has landed and every eviction has run.
        func settled() async {
            for read in reads { await read.land() }
            await eviction?.value
        }
    }

    /// Brings the library in step with the bundles listed on disk.
    ///
    /// Every listed bundle this copy does not hold is read
    /// (``requestRead(of:purpose:)``), and its landing adopts it, re-binds a
    /// VM whose bundle moved, catches up the VM it holds, or lists it as a
    /// bundle a read refuses. What the listing alone decides is done at once:
    /// a row of a bundle that is no VM whose bundle is no longer listed
    /// leaves, and a listed bundle nothing lists gets a ``PendingBundle``
    /// row. A VM at rest whose bundle is no longer listed is evicted once the
    /// reads of the bundles no VM is built from have landed, since its bundle
    /// may have moved to one of them.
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
            presentError(error, about: .library)
            return ReconcilePass(reads: [], eviction: nil)
        }
        // A read of a bundle no longer listed says nothing the library keeps.
        let listedKeys = Set(diskBundles.map(VMBundleIdentity.nameKey))
        for (key, read) in bundleReads where !listedKeys.contains(key) {
            read.landed?.cancel()
            bundleReads[key] = nil
        }
        // A bundle this copy holds is a VM already, and no other copy writes
        // it, so it is not read.
        let reads = diskBundles.compactMap { bundleURL -> BundleRead? in
            if instances.contains(where: { $0.activity.holdsRunLock && isSameBundle($0.bundleURL, bundleURL) }) {
                return nil
            }
            return requestRead(of: bundleURL, purpose: .reconcile)
        }

        // Keyed on the listing rather than on what was read, so a bundle
        // whose configuration is momentarily unreadable keeps its VM.
        let listed = Set(diskBundles.compactMap(storageService.bundleIdentity(at:)))
        var changed = entries
        var left: [LibraryEntry] = []
        for entry in entries {
            guard let rowURL = entry.bundleRowURL, !isListed(rowURL, in: listed) else { continue }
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
        let vanished = instances.filter { !isListed($0.bundleURL, in: listed) }
        let movedTo = reads.filter { read in !instances.contains { isSameBundle($0.bundleURL, read.url) } }
        var eviction: Task<Void, Never>?
        if movedTo.isEmpty {
            evict(vanished, unlistedIn: listed)
        } else if !vanished.isEmpty {
            eviction = Task { [weak self] in
                for read in movedTo { await read.land() }
                self?.evictStillVanished(vanished)
            }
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
        return ReconcilePass(reads: reads, eviction: eviction)
    }

    /// Whether the bundle at `url` is one of `listed`.
    private func isListed(_ url: URL, in listed: Set<VMBundleIdentity>) -> Bool {
        storageService.bundleIdentity(at: url).map(listed.contains) ?? false
    }

    /// Evicts each of `vanished` whose bundle a fresh listing still lacks —
    /// none read since re-bound it to a bundle it lists.
    private func evictStillVanished(_ vanished: [VMInstance]) {
        guard let bundles = try? storageService.listVMBundles() else { return }
        evict(vanished, unlistedIn: Set(bundles.compactMap(storageService.bundleIdentity(at:))))
    }

    /// Evicts each of `vanished` still in the library whose bundle `listed`
    /// lacks. Only a VM at rest is evicted: one an operation holds keeps its
    /// row until the operation ends, and the next pass finds it.
    private func evict(_ vanished: [VMInstance], unlistedIn listed: Set<VMBundleIdentity>) {
        let evicted = vanished.filter { instance in
            guard entries.contains(where: { $0.vm === instance }), !isListed(instance.bundleURL, in: listed),
                (try? instance.activity.remove()) != nil
            else { return false }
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
            _ = try await Task.detached { try reader.files(at: staged).readAdmission() }.value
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
        guard arrival.finishPublishing() else { try await withdraw(arrival, read: published) }
        switch published {
        case .unreadable(let bundle):
            logger.log(
                .error,
                "\(arrival.kind.displayNoun, privacy: .public) of '\(arrival.name, privacy: .public)' is in the library as a bundle it can't read: \(bundle.file.fileName, privacy: .public) \(String(describing: bundle.file.problems), privacy: .public)"
            )
            admitUnreadable(bundle, publishedBy: arrival)
            throw ArrivalError.unreadable(bundle.file)
        case .scanned(let scanned):
            switch changeEntries({ adopt(scanned, publishing: arrival, into: &$0) }) {
            case .adopted(let instance), .alreadyAdopted(let instance), .rebound(let instance):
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
        _ arrival: VMArrival, read published: ScannedOrUnreadable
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
            case .scanned(let bundle): _ = changeEntries { adopt(bundle, publishing: arrival, into: &$0) }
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
            let url =
                switch entry {
                case .vm(let instance): instance.bundleURL
                case .arriving(let arrival): arrival.destinationURL
                case .unreadable(let bundle): bundle.bundleURL
                case .pending(let bundle): bundle.bundleURL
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
