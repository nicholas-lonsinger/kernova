import Foundation
import KernovaCommandModel
import KernovaKit
import KernovaLogging

/// The library verbs — create, clone, rename, delete, import, and the cancel
/// that stops any of them still writing a bundle.
extension VMCommandCore {
    // MARK: - Bounded Copies

    /// Bounds the blocking bundle copies import runs.
    ///
    /// Uncapped, a large multi-select drop would spawn N concurrent blocking
    /// `FileManager` calls on Swift's cooperative pool and saturate it. The cap is
    /// small: copies serialize at the device anyway, so a low bound avoids
    /// cross-volume disk thrash without losing throughput.
    private static let copyQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()

    /// Runs blocking file work off the cooperative pool on the bounded
    /// ``copyQueue``, awaiting its result.
    static func runBoundedCopy<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            copyQueue.addOperation {
                continuation.resume(with: Result(catching: work))
            }
        }
    }

    // MARK: - Rename

    /// Renames a VM to `newName` as ``VMLibrary/validatedName(_:for:)`` takes
    /// it, refusing a name another VM or arrival goes by; a name its bundle
    /// already stores is a no-op.
    ///
    /// What the rename takes is wider than what the sidebar and the settings
    /// pane offer — ``VMCapabilityCatalog/accepts(_:on:)`` states the split.
    package func rename(_ selector: VMSelector, to newName: String) throws {
        let instance = try resolve(selector)
        let name = try library.validatedName(newName, for: instance.id)
        guard name != instance.bundle.configuration.name else { return }
        try require(.rename, on: instance)
        logger.log(
            .debug,
            "Renaming '\(instance.name, privacy: .public)' to '\(name, privacy: .public)'")
        let write = try edit(VMCapability.rename, on: instance, verb: .rename) { permit in
            library.updateConfiguration(permit) { $0.name = name }
        }
        switch write {
        case .saved:
            return
        case .refused(let refusal):
            throw refusalError(refusal, on: instance, verb: .rename)
        case .notSaved:
            throw CommandError.operationFailed(
                verb: .rename,
                message:
                    "\u{201C}\(instance.name)\u{201D} could not be renamed — the change was not saved."
            )
        }
    }

    // MARK: - Arrival Outcomes

    /// The outcome of `arrival` for the caller that waits on it: the VM its
    /// bundle became, or the failure thrown here — and reported nowhere else,
    /// unless the waiter has gone by the time it settles or the arrival was
    /// begun unawaited (``VMArrival/isAwaited``), whose failure is reported as
    /// it settles — either way, unless the config check is its report
    /// (``VMArrival/isReportedByTheCheck(_:)``).
    ///
    /// Awaiting ``VMArrival/settled`` does not return early when the waiting
    /// task is cancelled, so whether the waiter is still there is read after
    /// the outcome is known. A cancel the user took throws and reports nothing.
    func awaitOutcome(of arrival: VMArrival) async throws -> VMInstance {
        do {
            return try await arrival.settled.value
        } catch {
            guard let failure = arrival.failure(for: error) else {
                throw CommandError.operationFailed(
                    verb: arrival.kind.verb,
                    message: "The \(arrival.kind.displayNoun.lowercased()) was cancelled.")
            }
            if Task.isCancelled, arrival.isAwaited, !VMArrival.isReportedByTheCheck(error) {
                report(failure, on: nil)
            }
            throw failure
        }
    }

    // MARK: - Create

    /// Writes a new VM's bundle and a main disk image of `diskSizeInGB`,
    /// answering the row the write fills.
    ///
    /// `startAfterCreate` boots the VM once its bundle is on disk; a failed
    /// write starts nothing.
    ///
    /// `guestAccountPassword` answers for the macOS account `configuration`
    /// names, and is held for the VM as
    /// ``provideGuestAccountPassword(_:password:)`` holds one — whether or not
    /// anything is started, so a Start taken later in the session asks nothing
    /// either. A parameter rather than a call the caller makes afterwards
    /// because the chained start is this verb's own, and one it refused would
    /// reach the user as a failure nobody asked for.
    ///
    /// Refuses what that verb refuses: a password macOS will not take, and one
    /// given for a configuration naming no account. Refuses too a name
    /// ``VMLibrary/validatedName(_:for:)`` refuses — one another VM or arrival
    /// goes by — and writes the name trimmed.
    @discardableResult
    func create(
        configuration requested: VMConfiguration, diskSizeInGB: Int, startAfterCreate: Bool,
        guestAccountPassword: String?
    ) throws -> VMSummary {
        var named = requested
        named.name = try library.validatedName(requested.name, for: nil)
        let configuration = named
        let bundleURL: URL
        let staged: VMStagedBundle
        do {
            bundleURL = try storageService.bundleURL(for: configuration)
            staged = try VMStagedBundle.mint(in: storageService)
        } catch {
            logger.log(
                .error,
                "Failed to derive bundle URL for new VM '\(configuration.name, privacy: .public)': \(error.localizedDescription, privacy: .public)"
            )
            throw CommandError.failed(verb: .create, error: error)
        }

        // Before the write, so a password macOS turns down refuses a create that
        // has put nothing on disk. Held whether or not anything is started: the
        // account is owed until a boot spends it, and a Start taken later in the
        // session asks nothing.
        if let guestAccountPassword {
            try holdGuestAccountPassword(
                guestAccountPassword, for: configuration.id, configuredAs: configuration)
        }

        let storage = storageService
        let diskImages = diskImageService
        let name = configuration.name
        let autoStart: @MainActor (VMInstance) -> [VMFollowUp] = { [weak self] instance in
            guard let self else { return [] }
            logger.log(.notice, "Auto-starting new VM '\(name, privacy: .public)'")
            return [self.startFollowUp(instance, identity: .unavailable)]
        }
        let arrival = library.beginArrival(
            kind: .creating, configuration: configuration, destination: bundleURL,
            staged: staged, source: nil, awaited: false,
            write: { staged in
                // Off the bounded `copyQueue`, which exists to serialize the
                // multi-gigabyte copies import makes: this write is
                // a `createDirectory` and one small atomic `config.json`, and
                // queueing it behind two in-flight imports would hold the new
                // VM at "Creating…" for their copies.
                try await Task.detached {
                    try storage.createVMBundle(at: staged.url)
                    try staged.writeInitial(configuration)
                }.value
                try await diskImages.createDiskImage(
                    at: staged.layout.diskImageURL, sizeInGB: diskSizeInGB)
            },
            whenAdopted: startAfterCreate ? autoStart : nil)
        library.selectArrival(arrival.id)
        return summary(arrival)
    }

    // MARK: - Clone

    /// Copies the VM's bundle into a new one, as `outcome` — `nil` follows the
    /// app's clone preference (``AppPreferences/cloneOutcome(for:)``). New
    /// Machine is refused for a VM that does not offer it
    /// (``VMConfiguration/offersNewMachineClone``).
    ///
    /// `waitForOutcome` answers the VM the copy became, throwing the copy's
    /// failure to this call alone; without it the arrival's row is answered at
    /// once, and a failure reaches ``onFailure``. Either way the arrival is
    /// registered before this call first suspends.
    @discardableResult
    package func clone(
        _ selector: VMSelector, outcome: CloneOutcome?, waitForOutcome: Bool
    ) async throws -> VMSummary {
        guard waitForOutcome else { return try beginClone(selector, outcome: outcome) }
        return summary(
            try await awaitOutcome(of: registerClone(selector, outcome: outcome, awaited: true)))
    }

    /// The clone nobody waits on, which never suspends: the arrival is
    /// registered and its row answered in the caller's own turn.
    /// ``clone(_:outcome:waitForOutcome:)`` without `waitForOutcome`
    /// is this.
    @discardableResult
    func beginClone(
        _ selector: VMSelector, outcome: CloneOutcome?
    ) throws -> VMSummary {
        summary(try registerClone(selector, outcome: outcome, awaited: false))
    }

    /// Holds the source for a clone's copy and registers the clone's arrival,
    /// with no suspension point between the decision and the registration.
    ///
    /// ``VMOperationKind/copyingOut(_:)`` holds the source only while its files
    /// and state are copied into the staged bundle, in the mode the source's
    /// phase admits (``VMAdmission/cloneMode(phase:facts:)``); the arrival's
    /// write then lays down the clone's configuration. An Exact Copy of a
    /// suspended or live source arrives suspended on the source's saved
    /// state, and every other clone arrives stopped.
    private func registerClone(
        _ selector: VMSelector, outcome: CloneOutcome?, awaited: Bool
    ) throws -> VMArrival {
        let instance = try resolve(selector)

        let resolved = outcome ?? preferences.cloneOutcome(for: instance.configuration)
        guard resolved == .exactCopy || instance.configuration.offersNewMachineClone else {
            throw CommandError.unsupported(capability: "cloning as a New Machine")
        }
        let generateNewID = resolved == .newMachine

        // Arrivals included, so two clones taken in quick succession never pick
        // the same name.
        var clonedConfig = instance.configuration.clonedForNewInstance(
            existingNames: library.names(excluding: nil))

        if generateNewID {
            // A source with no address and no device leaves minting to the
            // change that gives the clone one (`applyNetworkMode`).
            clonedConfig.macAddress = nil
            if instance.configuration.macAddress != nil || clonedConfig.networkEnabled {
                clonedConfig.mintMACAddressIfNeeded()
            }
            if clonedConfig.guestOS == .macOS {
                clonedConfig.machineIdentifierData = library.virtualizationHost.makeMacMachineIdentifier()
            }
            if clonedConfig.bootMode == .efi || clonedConfig.bootMode == .linuxKernel {
                clonedConfig.genericMachineIdentifierData = library.virtualizationHost.makeGenericMachineIdentifier()
            }
        } else {
            // Keep mode mints only what there is no identity to keep: a source
            // whose identifier lives in the bundle file alone hands it to the
            // clone through ``CloneCopy``, untouched here.
            if clonedConfig.guestOS == .macOS, instance.effectiveMachineIdentifierData == nil {
                clonedConfig.machineIdentifierData = library.virtualizationHost.makeMacMachineIdentifier()
                logger.log(
                    .notice,
                    "Clone of '\(instance.name, privacy: .public)' had no machine identifier to keep — generated a new one"
                )
            }
            if clonedConfig.bootMode == .efi || clonedConfig.bootMode == .linuxKernel,
                clonedConfig.genericMachineIdentifierData == nil
            {
                clonedConfig.genericMachineIdentifierData = library.virtualizationHost.makeGenericMachineIdentifier()
                logger.log(
                    .notice,
                    "Clone of '\(instance.name, privacy: .public)' had no generic machine identifier to keep — generated a new one"
                )
            }
        }

        let bundleURL: URL
        let staged: VMStagedBundle
        do {
            bundleURL = try storageService.bundleURL(for: clonedConfig)
            staged = try VMStagedBundle.mint(in: storageService)
        } catch {
            logger.log(
                .error,
                "Failed to derive bundle URL for clone of '\(instance.name, privacy: .public)': \(error.localizedDescription, privacy: .public)"
            )
            throw CommandError.failed(verb: .clone, error: error)
        }

        let machineIdentifier = clonedConfig.guestOS == .macOS ? clonedConfig.machineIdentifierData : nil
        let registered = clonedConfig
        // What the clone's own state files start from — the source's host
        // state and snapshot list, which a return to the Ephemeral baseline
        // the copy may wait for leaves as they are.
        let starting = CloneCopy(
            of: instance.bundle, outcome: resolved, mode: .stopped,
            machineIdentifier: machineIdentifier)
        let copied = VMOutcome()
        do {
            try instance.activity.attemptWaitingOutRestorations(nil, resolving: copied) {
                [weak self, weak instance] copied in
                guard let self, let instance else { throw CancellationError() }
                try self.launchCloneCopy(
                    of: instance, outcome: resolved, machineIdentifier: machineIdentifier,
                    registered: registered, into: staged, resolving: copied)
            }
        } catch {
            throw failure(error, verb: .clone, on: instance)
        }

        let arrival = library.beginArrival(
            kind: .cloning, configuration: clonedConfig, destination: bundleURL, staged: staged,
            source: VMArrival.Source(bundleURL: instance.bundleURL, label: instance.name),
            starting: VMArrival.Starting(
                hostState: starting.hostState, hasSnapshots: !starting.snapshotManifest.isEmpty),
            awaited: awaited
        ) { _ in
            // The copy's failure is the clone's.
            try await copied.value()
        }
        library.selectArrival(arrival.id)
        return arrival
    }

    /// Holds `instance` for a clone's copy into `staged`, in the mode its
    /// phase admits now, and lays down the clone's configuration over the one
    /// the copy took — carrying the identity the clone was `registered` under —
    /// resolving `outcome` once both are written.
    ///
    /// Decided from the source as it stands, so a copy that waited out the
    /// source's return to its Ephemeral baseline copies what that left.
    private func launchCloneCopy(
        of instance: VMInstance, outcome resolved: CloneOutcome, machineIdentifier: Data?,
        registered: VMConfiguration, into staged: VMStagedBundle, resolving outcome: VMOutcome
    ) throws {
        let storage = storageService
        let virtualization = lifecycle.virtualizationService
        // The settled mode, as the catalog offers Clone in: an operation in
        // flight then refuses the copy as busy.
        let mode =
            VMAdmission.settledCloneMode(phase: instance.phase, facts: instance.admissionFacts)
            ?? .stopped
        // Run directly rather than on the bounded `copyQueue`: the source is
        // held for as long as the copy takes, and an APFS clone takes
        // milliseconds where a queued import copy can take minutes.
        let copy = CloneCopy(
            of: instance.bundle, outcome: resolved, mode: mode, machineIdentifier: machineIdentifier)
        let config = Self.cloneConfiguration(registered, over: copy.configuration)
        try instance.activity.launchCopyOut(mode, resolving: outcome) { context in
            let source = context.operation.bundle.url
            let ending: VMOperationEnding<Void>
            if context.mode == .live {
                // Only the files the saved state restores onto
                // (`CloneCopy.stateBoundPaths`) are copied inside the pause, so
                // the freeze does not grow with the snapshots an Exact Copy
                // carries.
                ending = try await virtualization.copyLive(
                    context.operation.instance, context,
                    savingStateTo: staged.layout.saveFileURL,
                    prepare: {
                        try await Task.detached {
                            try Self.copyOut(
                                copy, .settled, from: source, into: staged, storage: storage)
                        }.value
                    },
                    copy: {
                        try await Task.detached {
                            try Self.copyOut(
                                copy, .stateBound, from: source, into: staged, storage: storage)
                        }.value
                    })
                guard case .rest = ending else { return ending }
                // A New Machine boots cold: the state saved with its disks does
                // not restore under a new machine identifier.
                if !copy.carriesSavedState {
                    try await Task.detached {
                        try FileManager.default.removeItem(at: staged.layout.saveFileURL)
                    }.value
                }
            } else {
                try await Task.detached {
                    try Self.copyOut(
                        copy, .settledAndStateBound, from: source, into: staged,
                        storage: storage)
                }.value
                ending = .rest(.asStarted, ())
            }
            try await Task.detached { try staged.writeInitial(config) }.value
            return ending
        }
    }

    /// The configuration a clone registered as `registered` is written with,
    /// over `source` — what its copy took: the source's, carrying the clone's
    /// own identity.
    private static func cloneConfiguration(
        _ registered: VMConfiguration, over source: VMConfiguration
    ) -> VMConfiguration {
        var config = source.clonedForNewInstance(existingNames: [])
        config.id = registered.id
        config.name = registered.name
        config.createdAt = registered.createdAt
        config.macAddress = registered.macAddress
        config.machineIdentifierData = registered.machineIdentifierData
        config.genericMachineIdentifierData = registered.genericMachineIdentifierData
        return config
    }

    /// What a clone copies out of its source's bundle, read from the source's
    /// committed state in the step that admits the clone's hold on it — the
    /// same values the clone's arrival is filtered by.
    private struct CloneCopy: Sendable {
        let outcome: CloneOutcome
        /// How the copy is taken, which says where the source's saved state
        /// is: in its suspend slot, in a live guest's memory, or nowhere.
        let mode: VMCaptureMode
        /// The source's configuration, which names the disks to copy.
        let configuration: VMConfiguration
        /// The macOS machine identifier the clone boots as, written over any
        /// the copy brought across.
        let machineIdentifier: Data?
        /// What the clone's own state files start from — the defaults for a
        /// New Machine, the source's for an Exact Copy, its tags either way.
        let hostState: VMHostState
        let snapshotManifest: VMSnapshotManifest

        @MainActor
        init(
            of source: VMBundle, outcome: CloneOutcome, mode: VMCaptureMode,
            machineIdentifier: Data?
        ) {
            self.outcome = outcome
            self.mode = mode
            configuration = source.configuration
            self.machineIdentifier = machineIdentifier
            switch outcome {
            case .newMachine:
                hostState = .newMachine(cloning: source.hostState)
                snapshotManifest = VMSnapshotManifest()
            case .exactCopy:
                var carried = source.hostState
                carried.arriveAsCopy()
                // Settled whichever way the copy is taken: a live one parks a
                // slot of the guest it paused, and one from rest copies a
                // source its admission has already settled.
                carried.hasUnsettledSession = false
                hostState = carried
                snapshotManifest = source.snapshotManifest
            }
        }

        /// Whether the clone arrives on its source's saved state: an Exact
        /// Copy of a suspended or live source. A New Machine arrives without
        /// one, as a saved state does not restore under a new machine
        /// identifier.
        var carriesSavedState: Bool { outcome == .exactCopy && mode != .stopped }

        /// The bundle-relative files a saved state restores onto — internal
        /// disks, firmware state and the installer-disk copies
        /// (``VMBundleItems/capturedRelativePaths(for:layout:)``): what a live
        /// copy takes inside its pause.
        func stateBoundPaths(in source: VMBundleLayout) -> [String] {
            VMBundleItems.capturedRelativePaths(for: configuration, layout: source)
        }

        /// The bundle-relative files nothing writes while the clone holds its
        /// source: the hardware model for both outcomes, and for an Exact Copy
        /// its machine identifier and every snapshot the manifest lists.
        func settledPaths() -> [String] {
            var paths = [VMBundleLayout.hardwareModelRelativePath]
            if outcome == .exactCopy {
                paths.append(VMBundleLayout.machineIdentifierRelativePath)
                paths += snapshotManifest.snapshots.map {
                    VMBundleLayout.snapshotRelativePath(id: $0.id)
                }
            }
            return paths
        }
    }

    /// Which of a clone's files one ``copyOut(_:_:from:into:storage:)`` takes.
    private enum CloneCopyPart {
        /// The files and state files nothing writes under the hold
        /// (``CloneCopy/settledPaths()``), plus a suspended source's slot.
        case settled
        /// The files a saved state restores onto (``CloneCopy/stateBoundPaths(in:)``).
        case stateBound
        /// Both, for a source with no guest running.
        case settledAndStateBound
    }

    /// Clones `part` of what `copy` names out of the bundle at `source` into
    /// `staged`, creating `staged` first if it is not there yet.
    nonisolated private static func copyOut(
        _ copy: CloneCopy, _ part: CloneCopyPart, from source: URL, into staged: VMStagedBundle,
        storage: any VMStorageProviding
    ) throws {
        let sourceLayout = VMBundleLayout(bundleURL: source)
        let paths: [String] =
            switch part {
            case .settled: copy.settledPaths()
            case .stateBound: copy.stateBoundPaths(in: sourceLayout)
            case .settledAndStateBound:
                copy.stateBoundPaths(in: sourceLayout) + copy.settledPaths()
            }
        try storage.cloneVMBundle(from: source, to: staged.url, relativePaths: paths)
        guard part != .stateBound else { return }
        // A live copy's saved state is written into the clone by VZ; a
        // suspended one's is the slot, which admission found on disk and the
        // hold keeps there.
        if copy.carriesSavedState, copy.mode == .suspended {
            try VMBundleItems.copyItems(
                [VMBundleLayout.saveFileRelativePath], from: source, to: staged.url,
                ifMissing: .unchecked)
        }
        if let machineIdentifier = copy.machineIdentifier {
            try machineIdentifier.write(to: staged.layout.machineIdentifierURL, options: .atomic)
        }
        // After the snapshot directories: reading the manifest back reads each
        // snapshot's own configuration.
        try staged.update(.snapshotManifest) { $0 = copy.snapshotManifest }
        try staged.update(.hostState) { $0 = copy.hostState }
    }

    // MARK: - Import

    /// Copies the `.kernova` bundle at `path` into the library, obtaining the
    /// grant this sandboxed process needs to read it first — the whole of
    /// what separates this from ``importVM(from:waitForOutcome:)``.
    @discardableResult
    package func importVM(atPath path: String, waitForOutcome: Bool) async throws -> VMSummary {
        let source = URL(fileURLWithPath: path)
        try await requireSourceAuthority(.importVM).requireReadAccess(to: source, as: .vmBundle)
        return try await importVM(from: source, waitForOutcome: waitForOutcome)
    }

    /// Copies one `.kernova` bundle into the library — answering the existing
    /// VM when the source is already in the library by identifier, joining
    /// the arrival already importing it when one is, and refusing, copying
    /// nothing, when it is a bundle in the library Kernova can't read or any
    /// other bundle in the VMs directory.
    ///
    /// Awaits the read of a source outside the VMs directory, whose row is
    /// the import's meanwhile (``PendingImport``), whether or not it waits
    /// for the outcome. Cancelling the calling task while the read waits ends
    /// the import, as the row's own cancel does, leaving nothing behind.
    ///
    /// `waitForOutcome` is ``clone(_:outcome:waitForOutcome:)``'s. A bundle
    /// in the library that Kernova can't read or has not read is no VM, so the
    /// import throws ``VMArrival/unreadableFailure(_:kind:name:)`` or
    /// ``VMArrival/inVMsFolderFailure(_:isBeingRead:)``.
    @discardableResult
    func importVM(from sourceURL: URL, waitForOutcome: Bool) async throws -> VMSummary {
        let start: VMImportStart
        switch try requestImports(of: [sourceURL], for: .script(waitsForOutcome: waitForOutcome))[0].get() {
        case .decided(let decided):
            start = decided
        case .reading(let pending):
            do {
                start = try await pending.outcome()
            } catch is CancellationError {
                throw CommandError.operationFailed(verb: .importVM, message: "The import was cancelled.")
            }
        }
        switch start {
        case .existing, .unreadable, .pending:
            return try summary(of: start)
        case .joined(let arrival), .started(let arrival):
            // A joined arrival's own initiating call already routes an
            // unwaited outcome.
            return waitForOutcome ? summary(try await awaitOutcome(of: arrival)) : summary(arrival)
        }
    }

    /// The imports nobody waits on — the app's own, from a drop or a Finder
    /// open — of each bundle at `urls`, which never suspend, each put in the
    /// folder `folder` identifies, if any, once it is decided. Each reports
    /// its own failure, but for a source the library lists and has not read
    /// yet: selecting its row is the whole answer in the app. Each read and
    /// copy holds `access`, the grants a drop's read of `urls` took, until it
    /// has read its bundle.
    func beginImports(
        from urls: [URL], intoFolder folder: UUID?, holding access: PasteboardFileAccess? = nil
    ) {
        for request in requestImports(of: urls, for: .app(folder: folder), holding: access) {
            switch request {
            case .success(.decided(let start)): reportRefusal(of: start)
            case .success(.reading): continue
            case .failure(let error): report(error, on: nil)
            }
        }
    }

    /// The row an import's caller is answered with; one whose source is in
    /// the library as a bundle Kernova can't read, or has not read yet, is
    /// refused, naming its file.
    private func summary(of start: VMImportStart) throws(CommandError) -> VMSummary {
        switch start {
        case .existing(let instance): summary(instance)
        case .joined(let arrival), .started(let arrival): summary(arrival)
        case .unreadable(let row): throw VMArrival.unreadableFailure(row.file, kind: .importing, name: row.name)
        case .pending(let bundle): throw VMArrival.inVMsFolderFailure(bundle.bundleURL, isBeingRead: true)
        }
    }

    /// Reports the refusal `start` answers an import nobody awaits with, if
    /// any (``summary(of:)``) — but for a source the library lists and has not
    /// read yet, whose row the import selected.
    private func reportRefusal(of start: VMImportStart) {
        if case .pending = start { return }
        do throws(CommandError) {
            _ = try summary(of: start)
        } catch {
            report(error, on: nil)
        }
    }

    /// Where an import stands as it is asked for.
    private enum ImportRequest {
        /// Decided at once: its source is in the VMs directory, which nothing
        /// reads (``memberStart(of:)``).
        case decided(VMImportStart)
        /// Its source's read is under way, and its landing decides it.
        case reading(PendingImport)
    }

    /// Who an import answers.
    private enum ImportCaller {
        /// The app's own doors, which nothing awaits: the import reports its
        /// own failure, and puts what it becomes in the folder `folder`
        /// identifies, if any.
        case app(folder: UUID?)
        /// A script, which awaits the read's landing, and the arrival's
        /// outcome when `waitsForOutcome` (``VMArrival/isAwaited``).
        case script(waitsForOutcome: Bool)

        var folder: UUID? {
            if case .app(let folder) = self { folder } else { nil }
        }

        var awaitsOutcome: Bool {
            if case .script(let waits) = self { waits } else { false }
        }
    }

    /// Asks for the import of each bundle at `urls`, never suspending: one in
    /// the VMs directory is decided at once, and every other one's read is
    /// started under a row of its own (``PendingImport``), whose landing
    /// decides it (``land(_:read:for:holding:)``).
    ///
    /// Those decided at once go in the caller's folder in one write. Then the
    /// first import is selected — in that folder when it took it — unless an
    /// arrival or an import being read holds the selection.
    private func requestImports(
        of urls: [URL], for caller: ImportCaller, holding access: PasteboardFileAccess? = nil
    ) -> [Result<ImportRequest, CommandError>] {
        let requests = urls.map { url in
            Result { () throws(CommandError) -> ImportRequest in
                // The bundle may be reached through a link, so every step reads
                // and names the bundle the path resolves to.
                let sourceURL = url.resolvingSymlinksInPath()
                if isInVMsDirectory(sourceURL) { return .decided(try memberStart(of: sourceURL)) }
                return .reading(beginRead(of: sourceURL, for: caller, holding: access))
            }
        }
        let decided = requests.compactMap { request -> VMImportStart? in
            if case .success(.decided(let start)) = request { start } else { nil }
        }
        let section = put(decided, inFolder: caller.folder)
        if !library.isWatchingArrival, let first = requests.lazy.compactMap({ try? $0.get() }).first {
            switch first {
            case .decided(let start): select(start, in: section)
            case .reading(let pending): library.selectArrival(pending.id)
            }
        }
        return requests
    }

    /// Starts the read of `sourceURL`, a bundle outside the VMs directory,
    /// under a row of its own, which holds `access` until the import it lands
    /// as has read the bundle.
    private func beginRead(
        of sourceURL: URL, for caller: ImportCaller, holding access: PasteboardFileAccess?
    ) -> PendingImport {
        let files = VMBundleFiles(url: sourceURL, access: storageService.bundleFiles)
        let pending = PendingImport(sourceURL: sourceURL) { [weak self] pending in
            let read: Result<VMBundleAdmission, any Error>
            do {
                read = .success(try await files.readAdmission())
            } catch {
                read = .failure(error)
            }
            guard let self else { throw CancellationError() }
            return try self.land(pending, read: read, for: caller, holding: access)
        }
        library.register(pending)
        return pending
    }

    /// Lands `pending`'s read, which found `read`, in one main-actor step:
    /// removes its row and, unless the import was cancelled, decides it
    /// (``decideImport(of:admitted:awaited:holding:)``), puts what it became
    /// in the caller's folder, and hands it the row's selection. A failure
    /// the app's own door met is reported here, a script's thrown to it.
    private func land(
        _ pending: PendingImport, read: Result<VMBundleAdmission, any Error>, for caller: ImportCaller,
        holding access: PasteboardFileAccess?
    ) throws -> VMImportStart {
        let wasSelected = library.remove(pending)
        guard !Task.isCancelled else {
            if wasSelected { library.reconcileSelection() }
            throw CancellationError()
        }
        let start: VMImportStart
        do throws(CommandError) {
            start = try decideImport(
                of: pending.sourceURL, admitted: read, awaited: caller.awaitsOutcome, holding: access)
        } catch {
            if wasSelected { library.reconcileSelection() }
            if case .app = caller { report(error, on: nil) }
            throw error
        }
        let section = put([start], inFolder: caller.folder)
        if wasSelected { select(start, in: section) }
        if case .app = caller { reportRefusal(of: start) }
        return start
    }

    /// Puts each of `starts` a folder takes — a VM, or an arrival — in the
    /// folder `folder` identifies, in one write, answering that folder's
    /// section: `nil` with no folder or nothing to put, and when the write
    /// fails, which is reported apart from the imports, which run on outside
    /// the folder.
    private func put(_ starts: [VMImportStart], inFolder folder: UUID?) -> SidebarSectionID? {
        let members = starts.filter {
            switch $0 {
            case .unreadable, .pending: false
            case .existing, .joined, .started: true
            }
        }
        guard let folder, !members.isEmpty else { return nil }
        do {
            try library.add(members.map(\.id), toFolder: folder)
            return .folder(folder)
        } catch {
            logger.log(
                .error,
                "Couldn't put \(members.count, privacy: .public) import(s) in a folder: \(error.localizedDescription, privacy: .public)"
            )
            library.surfaceError(
                error.localizedDescription, title: "Couldn\u{2019}t Add to the Folder", about: .library)
            return nil
        }
    }

    /// Selects the row `start` answers, in `section` when its folder took
    /// it: an arrival just started on an arrival's terms
    /// (``VMLibrary/selectArrival(_:in:)``), anything else revealed — a bundle
    /// in the library Kernova can't read or has not read yet, which no folder
    /// takes, in the library.
    private func select(_ start: VMImportStart, in section: SidebarSectionID?) {
        switch start {
        case .started(let arrival): library.selectArrival(arrival.id, in: section)
        case .existing, .joined: library.selectRevealing(start.id, in: section)
        case .unreadable, .pending: library.selectRevealing(start.id)
        }
    }

    /// Decides the import of the bundle at `sourceURL` from what its read
    /// found, `admitted`, against the library as it stands: the VM or arrival
    /// already holding its identifier, the row of an earlier copy Kernova
    /// can't read, or a new arrival — whose identifier, name and destination
    /// are claimed, and row registered, before its copy starts, which holds
    /// `access` until it has read the bundle.
    ///
    /// Synchronous, and reading nothing: the decision and the claim are one
    /// main-actor step, so every other import's and every library read's
    /// landing comes wholly before it, seen here, or wholly after, seeing this
    /// one's arrival. The copies then run concurrently.
    private func decideImport(
        of sourceURL: URL, admitted: Result<VMBundleAdmission, any Error>, awaited: Bool,
        holding access: PasteboardFileAccess?
    ) throws(CommandError) -> VMImportStart {
        do {
            let vmsDir = try storageService.vmsDirectory
            // A core file with a problem no repair makes refused the import in
            // the read, before anything is copied. A `config.json` or manifest
            // whose every problem has a repair is copied as it is, and the
            // library lists the copy for the check; the copy's host state is
            // the import's own write, which repairs it.
            let source = try admitted.get()
            let config = source.configuration

            // A copy elsewhere of a bundle already in the library by UUID —
            // answered with it rather than re-imported.
            switch library.entries.first(where: { $0.id == config.id })?.addressable {
            case .vm(let existing):
                logger.log(
                    .info,
                    "VM '\(config.name, privacy: .public)' already in library — answering the existing instance"
                )
                return .existing(existing)
            case .arriving(let arrival):
                return .joined(arrival)
            case nil:
                break
            }
            // A copy made before is in the library as a bundle Kernova can't
            // read, which the check repairs; another would be a second row.
            if let row = library.entries.lazy.compactMap(\.unreadable).first(where: { $0.vmID == config.id }) {
                logger.log(
                    .notice,
                    "VM '\(config.name, privacy: .public)' already in library as \(row.bundleURL.lastPathComponent, privacy: .public), which can't be read — nothing imported"
                )
                return .unreadable(row)
            }

            var hostState = source.hostState
            hostState.arriveAsCopy()
            // The source's name where no VM or arrival goes by it, else the
            // first free one from it, written into the copy it arrives as.
            var named = config
            named.name = library.freeName(from: config.name)
            let name = named.name
            return .started(
                library.beginArrival(
                    kind: .importing, configuration: named,
                    destination: library.reserveDestination(for: sourceURL, in: vmsDir),
                    staged: try VMStagedBundle.mint(in: storageService),
                    source: .importing(sourceURL),
                    starting: VMArrival.Starting(hostState: hostState, hasSnapshots: source.hasSnapshots),
                    awaited: awaited,
                    write: { [logger] staged in
                        try await Self.runBoundedCopy {
                            try withExtendedLifetime(access) { try VMBundleItems.copy(sourceURL, to: staged.url) }
                            try Self.name(staged, name)
                            if let repaired = try staged.arriveHostStateAsCopy() {
                                logger.log(
                                    .notice,
                                    "Import of \(sourceURL.lastPathComponent, privacy: .public) wrote its copy's \(repaired.fileName, privacy: .public) with the defaults for \(String(describing: repaired.problems), privacy: .public)"
                                )
                            }
                        }
                    }))
        } catch {
            logger.log(
                .error,
                "Failed to import VM from \(sourceURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            throw CommandError.failed(verb: .importVM, error: error)
        }
    }

    /// Where `bundleURL`, a bundle in the VMs directory, stands: a member, not
    /// something to import. One a row lists is answered by its row, from the
    /// listing alone, so nothing reads it or waits on another process's write
    /// claim on it; one no row lists yet — its configuration landed after the
    /// directory last changed, which no event reports — is listed first; one
    /// the listing doesn't admit is refused.
    private func memberStart(of bundleURL: URL) throws(CommandError) -> VMImportStart {
        if library.entry(listingBundleAt: bundleURL) == nil { library.reconcileWithDisk() }
        switch library.entry(listingBundleAt: bundleURL) {
        case .vm(let existing):
            logger.log(
                .info, "VM '\(existing.name, privacy: .public)' already in library — answering the existing instance")
            return .existing(existing)
        case .unreadable(let row):
            return .unreadable(row)
        case .pending(let bundle):
            logger.log(
                .notice,
                "\(bundleURL.lastPathComponent, privacy: .public) is in the VMs directory and not read yet — nothing imported"
            )
            return .pending(bundle)
        case .arriving, .pendingImport, nil:
            logger.log(
                .notice,
                "\(bundleURL.lastPathComponent, privacy: .public) is in the VMs directory and not listed — nothing imported"
            )
            throw VMArrival.inVMsFolderFailure(bundleURL, isBeingRead: false)
        }
    }

    /// Whether `url` names an item directly in the VMs directory, however the
    /// URL spells it.
    private func isInVMsDirectory(_ url: URL) -> Bool {
        guard let vmsDir = try? storageService.vmsDirectory,
            let parent = FileIdentity(at: url.deletingLastPathComponent())
        else { return false }
        return parent == FileIdentity(at: vmsDir)
    }

    /// Writes `name` into the `config.json` an import copied into `staged`,
    /// where it stores another.
    ///
    /// A `config.json` a strict read refuses stays as the copy left it: the
    /// bundle publishes as a row Kernova can't read, which no name addresses,
    /// and is named once the config check has repaired it.
    nonisolated private static func name(_ staged: VMStagedBundle, _ name: String) throws {
        do {
            try staged.update(.configuration) { $0.name = name }
        } catch is UnreadableConfigFile {
            return
        }
    }

    // MARK: - Cancel Preparing

    /// Cancels a create, clone or import, which then becomes no VM.
    ///
    /// An arrival still writing is stopped and its staged tree discarded once
    /// the uninterruptible copy settles. One already renaming into the VMs
    /// directory moves its published bundle to the Trash before it settles, so
    /// nothing following its outcome — a waiter, a create's auto-start — ever
    /// receives the VM. A VM is not something being prepared, so a cancel
    /// naming one is refused.
    package func cancelPreparing(_ selector: VMSelector, consent: Consent) throws {
        let arrival: VMArrival
        switch try resolveEntry(selector) {
        case .vm(let instance): throw invalidState(instance)
        case .arriving(let found): arrival = found
        }
        guard consent.covers(.cancelPreparing) else {
            guard !arrival.isCancelling else { return }
            throw CommandError.confirmationRequired(Self.cancelPreparingPrompt(arrival.kind))
        }
        switch arrival.requestCancel() {
        case .cancelled:
            logger.log(
                .notice,
                "Cancelling \(arrival.kind.displayNoun, privacy: .public) for '\(arrival.name, privacy: .public)'"
            )
        case .withdrawn:
            logger.log(
                .notice,
                "Cancel confirmed while '\(arrival.name, privacy: .public)' was publishing — its bundle moves to the Trash"
            )
        case .alreadyCancelling:
            return
        case .adopted:
            throw invalidState(try resolve(selector))
        }
    }

    /// The refusal a create, clone or import cancel raises.
    package static func cancelPreparingPrompt(_ kind: VMArrival.Kind) -> ConfirmationPrompt {
        ConfirmationPrompt(
            kind: .cancelPreparing,
            title: kind.cancelAlertTitle,
            message:
                "The operation will be stopped and any partially copied files will be removed.",
            confirmTitle: kind.cancelLabel,
            dismissTitle: "Continue")
    }

    // MARK: - Delete

    /// Deletes the VM's bundle and the external files named in `alsoRemoving`.
    ///
    /// `permanently` bypasses the Trash. Files shared with another VM are never
    /// deleted even when their id is passed. Once the VM is gone, any named file
    /// that stayed throws ``CommandError/filesKept(_:)``.
    package func delete(
        _ selector: VMSelector, permanently: Bool, alsoRemoving: Set<UUID>, consent: Consent
    ) async throws {
        // Resolution is the membership re-check: a delete sheet is window-modal
        // but doesn't disable the menu bar, so two sheets can be queued for the
        // same VM and the second confirm names a VM the first already removed.
        let instance = try resolve(selector)
        // The sheet leaves the menu key equivalents live, so a Start or Resume
        // can land between opening it and confirming, which is what this
        // re-check catches — trashing the bundle then would pull the disk
        // image out from under a guest that is running or about to be.
        try require(.delete, on: instance)
        var toDelete: [ExternalAttachment] = []
        if !alsoRemoving.isEmpty {
            toDelete = await externalAttachments(for: instance).filter {
                alsoRemoving.contains($0.id) && !$0.isShared
            }
        }
        guard consent.covers(.deleteVM) else {
            throw CommandError.confirmationRequired(
                Self.deletePrompt(instance, permanently: permanently, externals: toDelete))
        }
        // One operation from the bundle's removal to the last external file's,
        // so nothing can start the VM, or be decided against it, while its
        // files go — and a Start that landed while the externals resolved is
        // what refuses it here.
        let kept: [FilesKept.File]
        do {
            kept = try await instance.activity.delete { context -> [FilesKept.File] in
                do {
                    if permanently {
                        try storageService.permanentlyDeleteVMBundle(at: context.bundle.url)
                    } else {
                        try storageService.deleteVMBundle(at: context.bundle.url)
                    }
                } catch {
                    logger.log(
                        .error,
                        "Failed to delete VM '\(instance.name, privacy: .public)': \(error.localizedDescription, privacy: .public)"
                    )
                    throw CommandError.failed(
                        verb: .delete, error: error)
                }
                if permanently {
                    logger.log(
                        .notice,
                        "Permanently deleted VM '\(instance.name, privacy: .public)'")
                } else {
                    logger.log(
                        .notice,
                        "Moved VM '\(instance.name, privacy: .public)' to Trash")
                }
                // Externals go *after* the bundle, so a failure here leaves no
                // VM naming files that are gone.
                let vmName = instance.name
                var kept: [FilesKept.File] = []
                for attachment in toDelete {
                    if let file = await trashExternalFile(
                        at: URL(fileURLWithPath: attachment.path),
                        bookmark: attachment.reference.bookmark?.data,
                        label: attachment.label,
                        vmName: vmName,
                        permanently: permanently)
                    {
                        kept.append(file)
                    }
                }
                // Dropped in the step that removes the VM, with nothing
                // suspending in between.
                library.evict(instance)
                // After the evict with no suspension between: a delete sharing
                // this destination that suspends on its externals still counts
                // as a peer until its own evict, so only the last one out
                // finds none and discards.
                if let destination = instance.pendingSetupDownloadDestination {
                    lifecycle.discardSetupResumeData(
                        at: destination, leftBy: instance, permanently: permanently)
                }
                library.persistOrder()
                return kept
            }
        } catch {
            throw failure(error, verb: .delete, on: instance)
        }
        try Self.requireRemoved(kept, after: .vm(name: instance.name, permanently: permanently))
    }

    /// The refusal a VM delete raises, and the copy the delete sheet renders.
    ///
    /// The message enumerates what goes with the bundle, so it names the saved
    /// state and the snapshots when the bundle holds them. `externals` names
    /// the files outside the bundle a caller may choose to take too — a list of
    /// only shared or missing ones offers no choice, so the clause is left out
    /// unless one of them is selectable.
    package static func deletePrompt(
        _ instance: VMInstance, permanently: Bool, externals: [ExternalAttachment]
    ) -> ConfirmationPrompt {
        let name = "\u{201C}\(instance.name)\u{201D}"
        var items = ["its disks"]
        if instance.hasSaveFile { items.append("its saved state") }
        if !instance.snapshotManifest.snapshots.isEmpty { items.append("its snapshots") }
        let offersExternals = externals.contains(where: \.isSelectable)

        if permanently {
            // The VM heads the list rather than sitting in front of it, so a
            // bundle holding nothing else reads "X and its disks" instead of
            // splicing two clauses with a comma.
            let deleted = ListFormatter.localizedString(byJoining: [name] + items)
            let externalsClause = offersExternals ? ", plus any external files you choose," : ""
            return ConfirmationPrompt(
                kind: .deleteVM,
                title: "Delete \(name) Immediately?",
                message:
                    "\(deleted)\(externalsClause) will be deleted immediately, bypassing the "
                    + "Trash. You can't undo this action.",
                confirmTitle: "Delete Immediately",
                dismissTitle: "Cancel")
        }
        // Here the VM is the subject of its own sentence, so the list is what
        // travels with it.
        let taken = ListFormatter.localizedString(byJoining: items)
        let externalsClause = offersExternals ? ", and any external files you choose" : ""
        return ConfirmationPrompt(
            kind: .deleteVM,
            title: "Move \(name) to the Trash?",
            message: "\(name) moves to the Trash with \(taken)\(externalsClause).",
            confirmTitle: "Move to Trash",
            dismissTitle: "Cancel")
    }

    // MARK: - Attachment Projections

    /// The references behind ``externalAttachments(for:)`` — the kinds
    /// ``ExternalFileReference/Kind/isOfferedOnVMDelete`` admits, less the
    /// guest-agent installer disks.
    ///
    /// Those are the app's own: the macOS DMG is inside the app bundle, so
    /// trashing it would corrupt the app for every VM, and every Linux VM
    /// shares the one Linux disk.
    private func offeredExternalReferences(for instance: VMInstance) -> [ExternalFileReference] {
        let installers = Set(
            (instance.configuration.removableMedia ?? []).filter(instance.isGuestAgentInstaller).map(\.path))
        let agents = instance.bundleProducts.guestAgents
        return instance.configuration.externalFileReferences
            .filter {
                $0.kind.isOfferedOnVMDelete && !installers.contains($0.path) && !agents.isInstallerDisk(path: $0.path)
            }
    }

    /// ``externalAttachments(for:)`` of the VM `selector` names.
    func externalAttachments(of selector: VMSelector) async throws -> [ExternalAttachment] {
        await externalAttachments(for: try resolve(selector))
    }

    /// The external (non-bundle) files referenced by `instance` that the delete
    /// sheet offers to trash, each annotated with whether it is still there and
    /// which other VMs name the same file.
    ///
    /// One detached pass answers both: the syscalls block, so a stale or
    /// unreachable mount must not reach the main actor. Existence probes go
    /// through each reference's bookmark, and sharing compares the identity
    /// sets ``ExternalFileReference`` derives, which is what the trash itself
    /// acts on.
    func externalAttachments(for instance: VMInstance) async -> [ExternalAttachment] {
        let references = offeredExternalReferences(for: instance)
        guard !references.isEmpty else { return [] }
        let candidates = sharingCandidates(excluding: instance)
        return await Task.detached(priority: .userInitiated) { () -> [ExternalAttachment] in
            let targets = (references + candidates.flatMap(\.references)).resolvedTargets()
            let others = candidates.identified(resolvedTargets: targets)
            let bookmarksByPath = references.bookmarksByPath
            var missingByPath: [String: Bool] = [:]
            var attachments: [ExternalAttachment] = []
            for reference in references {
                let isMissing: Bool
                if let known = missingByPath[reference.path] {
                    isMissing = known
                } else {
                    isMissing = !SecurityScopedBookmark.fileExists(
                        atPath: reference.path, bookmark: bookmarksByPath[reference.path] ?? nil)
                    missingByPath[reference.path] = isMissing
                }
                attachments.append(
                    ExternalAttachment(
                        reference: reference,
                        sharedWithVMNames: Self.sharingVMNames(
                            matching: ExternalFileReference.fileIdentities(
                                forPath: reference.path,
                                resolvedTarget: reference.bookmark.flatMap { targets[$0.data] }),
                            among: others),
                        isMissing: isMissing))
            }
            return attachments
        }.value
    }

    /// ``sharingVMNames(forPath:bookmark:excluding:)`` excluding the VM
    /// `selector` names.
    func sharingVMNames(_ selector: VMSelector, path: String, bookmark: Data?) async throws
        -> [String]
    {
        await sharingVMNames(forPath: path, bookmark: bookmark, excluding: try resolve(selector))
    }

    /// Names of other VMs in the library naming the same file as
    /// `(path, bookmark)`.
    ///
    /// Only external paths count — a bundle-relative one is per-VM by
    /// construction and never reaches the projection. `instance` is excluded so
    /// the file isn't reported as shared with itself.
    ///
    /// The bookmark resolution runs detached: it blocks, and the caller is a
    /// main-actor surface.
    func sharingVMNames(
        forPath path: String, bookmark: Data?, excluding instance: VMInstance
    ) async -> [String] {
        let candidates = sharingCandidates(excluding: instance)
        guard !candidates.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) { () -> [String] in
            var targets = candidates.flatMap(\.references).resolvedTargets()
            if let bookmark, targets[bookmark] == nil,
                let target = SecurityScopedBookmark.resolvedTargetPath(bookmark)
            {
                targets[bookmark] = target
            }
            return Self.sharingVMNames(
                matching: ExternalFileReference.fileIdentities(
                    forPath: path, resolvedTarget: bookmark.flatMap { targets[$0] }),
                among: candidates.identified(resolvedTargets: targets))
        }.value
    }

    /// The names among `candidates` whose files intersect `identities`, in
    /// library order.
    ///
    /// Two VMs name the same file when their identity sets meet at any path —
    /// stored or resolved — which is what lets an unhealed sibling still block
    /// the trash of a file the subject already healed to its new home.
    nonisolated static func sharingVMNames(
        matching identities: Set<String>, among candidates: [(name: String, identities: Set<String>)]
    ) -> [String] {
        candidates.compactMap { $0.identities.isDisjoint(with: identities) ? nil : $0.name }
    }

    /// Every library VM but `instance`, snapshotted for the off-main sharing
    /// comparison.
    private func sharingCandidates(excluding instance: VMInstance)
        -> [ExternalFileReference.SharingCandidate]
    {
        library.instances.compactMap { other in
            guard other.id != instance.id else { return nil }
            return ExternalFileReference.SharingCandidate(
                name: other.name, references: other.configuration.externalFileReferences)
        }
    }
}

/// Where an import's source stands in the library once the import is
/// decided, or the arrival it started.
@MainActor
enum VMImportStart {
    case existing(VMInstance)
    case joined(VMArrival)
    case started(VMArrival)
    /// The source's VM is in the library as a bundle Kernova can't read.
    case unreadable(UnreadableVM)
    /// The source is a bundle in the VMs directory the library has not read
    /// yet.
    case pending(PendingBundle)

    var id: UUID {
        switch self {
        case .existing(let instance): instance.id
        case .joined(let arrival), .started(let arrival): arrival.id
        case .unreadable(let row): row.id
        case .pending(let bundle): bundle.id
        }
    }
}
