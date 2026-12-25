import Foundation
import KernovaCommandModel

/// Which of a bundle's state files one is, by the write path that repairs it.
enum VMBundleStateFileID: Sendable, Hashable {
    case configuration
    case hostState
    case snapshotManifest
    case usbPairings
    /// The `config.json` the snapshot with this identifier was taken under.
    case snapshotConfiguration(UUID)

    var relativePath: String {
        switch self {
        case .configuration: VMBundleLayout.configRelativePath
        case .hostState: VMBundleLayout.hostStateRelativePath
        case .snapshotManifest: VMBundleLayout.snapshotManifestRelativePath
        case .usbPairings: VMBundleLayout.usbPairingsRelativePath
        case .snapshotConfiguration(let id): VMBundleLayout.snapshotConfigRelativePath(id: id)
        }
    }
}

/// A state file a VM bundle holds, which only ``VMBundleFiles`` reads and
/// replaces: where it lives in the bundle and how its bytes map to a value.
///
/// Absence reads as the default for every file but a `config.json`, whose
/// absence means there is no configuration to read. A file that is present
/// but cannot be read or decoded throws ``UnreadableConfigFile``, so nothing
/// can mistake it for the default a later write would put over it.
struct VMBundleStateFile<Value: Equatable & Sendable>: Sendable {
    let id: VMBundleStateFileID
    /// Decodes the file's bytes, `nil` when the bundle holds no such file.
    /// `files` is the same coordinated access, for a value assembled from
    /// more than one file.
    private let decode: @Sendable (_ data: Data?, _ files: any VMBundleFileReading) throws -> Value
    fileprivate let encode: @Sendable (Value) throws -> Data
    /// The part of the value the file's bytes do not hold, which this Mac
    /// keeps for the bundle's directory (``VMLocalHostState``) and
    /// ``VMBundleFiles`` reads and keeps beside the file; `nil` for a file
    /// that holds the whole value.
    fileprivate let local: (WritableKeyPath<Value, VMLocalHostState> & Sendable)?
    /// Decodes bytes the strict decode refused again, recording every problem.
    fileprivate let diagnose: @Sendable (Data) -> ConfigFileDiagnosis

    private init(
        id: VMBundleStateFileID,
        decode: @escaping @Sendable (Data?, any VMBundleFileReading) throws -> Value,
        encode: @escaping @Sendable (Value) throws -> Data,
        local: (WritableKeyPath<Value, VMLocalHostState> & Sendable)?,
        diagnose: @escaping @Sendable (Data) -> ConfigFileDiagnosis
    ) {
        self.id = id
        self.decode = decode
        self.encode = encode
        self.local = local
        self.diagnose = diagnose
    }

    var relativePath: String { id.relativePath }

    /// The file's value as `files`, the bundle at `bundleURL`, holds it.
    /// `owner` names the file should it be unreadable; `nil` takes the VM its
    /// own `$.name` names.
    fileprivate func read(
        from files: any VMBundleFileReading, in bundleURL: URL,
        owner: UnreadableConfigFile.Owner? = nil
    ) throws(UnreadableConfigFile) -> Value {
        try value(of: bytes(from: files, in: bundleURL, owner: owner), in: files, bundleURL: bundleURL, owner: owner)
    }

    /// The file's value as a bundle joining the library is admitted with it:
    /// as ``read(from:in:owner:)`` reads it, or — where the strict decode
    /// refuses it and every problem has a repair — as the check's repair
    /// (``ConfigFileDiagnosis/repaired``) leaves it, beside the refusal.
    ///
    /// Throws the refusal when a problem has no repair.
    fileprivate func admitted(
        from files: any VMBundleFileReading, in bundleURL: URL,
        owner: UnreadableConfigFile.Owner? = nil
    ) throws(UnreadableConfigFile) -> (value: Value, refusal: UnreadableConfigFile?) {
        let data = try bytes(from: files, in: bundleURL, owner: owner)
        let strictFailure: any Error
        do {
            return (try decoded(data, in: files), nil)
        } catch {
            strictFailure = error
        }
        guard let data else { throw unreadable(in: bundleURL, owner: owner, .fileMissing) }
        let diagnosis = diagnose(data)
        let refusal = unreadable(diagnosed: diagnosis, with: strictFailure, in: bundleURL, owner: owner)
        guard let repaired = diagnosis.repaired, let value = try? decoded(repaired, in: files) else {
            throw refusal
        }
        return (value, refusal)
    }

    /// The file's bytes as `files`, the bundle at `bundleURL`, holds them,
    /// `nil` when there is no file.
    private func bytes(
        from files: any VMBundleFileReading, in bundleURL: URL, owner: UnreadableConfigFile.Owner?
    ) throws(UnreadableConfigFile) -> Data? {
        do {
            return try files.data(atRelativePath: relativePath)
        } catch {
            throw unreadable(in: bundleURL, owner: owner, .fileUnreadable(error))
        }
    }

    /// The value `data` decodes to, as this file of the bundle at `bundleURL`.
    ///
    /// A refusal decodes the same bytes again to say why.
    fileprivate func value(
        of data: Data?, in files: any VMBundleFileReading, bundleURL: URL,
        owner: UnreadableConfigFile.Owner? = nil
    ) throws(UnreadableConfigFile) -> Value {
        do {
            return try decoded(data, in: files)
        } catch {
            throw unreadable(refusing: data, with: error, in: bundleURL, owner: owner)
        }
    }

    /// The value `data` decodes to, throwing what the strict decode threw.
    fileprivate func decoded(_ data: Data?, in files: any VMBundleFileReading) throws -> Value {
        try decode(data, files)
    }

    /// `data` as the strict decode that threw `error` refused it, as this
    /// file of the bundle at `bundleURL`; the bytes are decoded again to say
    /// why.
    fileprivate func unreadable(
        refusing data: Data?, with error: any Error, in bundleURL: URL, owner: UnreadableConfigFile.Owner?
    ) -> UnreadableConfigFile {
        guard let data else { return unreadable(in: bundleURL, owner: owner, .fileMissing) }
        return unreadable(diagnosed: diagnose(data), with: error, in: bundleURL, owner: owner)
    }

    /// The file whose bytes a strict decode that threw `error` refused, those
    /// bytes diagnosed as `diagnosis`.
    private func unreadable(
        diagnosed diagnosis: ConfigFileDiagnosis, with error: any Error, in bundleURL: URL,
        owner: UnreadableConfigFile.Owner?
    ) -> UnreadableConfigFile {
        UnreadableConfigFile(
            location: .bundle(bundleURL, id), owner: owner,
            fallbackName: bundleURL.lastPathComponent, diagnosis: diagnosis, strictFailure: error)
    }

    fileprivate func unreadable(
        in bundleURL: URL, owner: UnreadableConfigFile.Owner?, _ issue: ConfigProblem.Issue
    ) -> UnreadableConfigFile {
        UnreadableConfigFile(
            location: .bundle(bundleURL, id),
            owner: owner ?? .virtualMachine(bundleURL.lastPathComponent),
            problems: [ConfigProblem(path: nil, issue: issue)])
    }

    /// A file in the `config.json` coding whose bytes decode as `Record`,
    /// which `assemble` turns into the value; absence reads as `empty()`, or
    /// as no file at all when `empty` is `nil`. `local` is the part of the
    /// value the record leaves out.
    private static func coded<Record: Codable & Sendable>(
        _ id: VMBundleStateFileID, empty: (@Sendable () -> Value)?,
        assemble: @escaping @Sendable (Record, any VMBundleFileReading) -> Value,
        encode: @escaping @Sendable (Value) -> Record,
        local: (WritableKeyPath<Value, VMLocalHostState> & Sendable)? = nil
    ) -> Self {
        Self(
            id: id,
            decode: { data, files in
                guard let data else {
                    guard let empty else { throw CocoaError(.fileReadNoSuchFile) }
                    return empty()
                }
                return assemble(
                    try VMConfiguration.makeJSONDecoder().decode(Record.self, from: data), files)
            },
            encode: { try VMConfiguration.makeJSONEncoder().encode(encode($0)) },
            local: local,
            diagnose: {
                ConfigFileDiagnosis(
                    decoding: Record.self, from: $0, decoder: VMConfiguration.makeJSONDecoder(),
                    encoder: VMConfiguration.makeJSONEncoder())
            })
    }

    /// A file whose bytes decode as the value itself, all but `local`.
    private static func coded(
        _ id: VMBundleStateFileID, empty: (@Sendable () -> Value)?,
        local: (WritableKeyPath<Value, VMLocalHostState> & Sendable)? = nil
    ) -> Self where Value: Codable {
        coded(id, empty: empty, assemble: { record, _ in record }, encode: { $0 }, local: local)
    }
}

extension VMBundleStateFile where Value == VMConfiguration {
    static var configuration: Self { coded(.configuration, empty: nil) }

    /// The configuration snapshot `id` was taken under.
    static func snapshotConfiguration(id: UUID) -> Self {
        coded(
            .snapshotConfiguration(id), empty: nil,
            assemble: { record, _ in record.configuration },
            encode: { VMSnapshotConfigurationRecord(configuration: $0) })
    }
}

/// A snapshot's `config.json`: the configuration it was taken under, whose
/// network device is read as the facts ``VMCapturedNetwork`` holds as well —
/// so the check lists an unrecognized one as a problem no default repairs.
private struct VMSnapshotConfigurationRecord: Codable, Sendable {
    let configuration: VMConfiguration

    init(configuration: VMConfiguration) {
        self.configuration = configuration
    }

    init(from decoder: any Decoder) throws {
        configuration = try VMConfiguration(from: decoder)
        _ = try VMCapturedNetwork(from: decoder)
    }

    func encode(to encoder: any Encoder) throws {
        try configuration.encode(to: encoder)
    }
}

/// A snapshot's `config.json`, its bytes read once, and what a bundle read
/// takes from them: the network device the snapshot reserves an address for,
/// the disk images a revert to it opens, and whether a strict read refuses
/// the file.
private struct VMSnapshotConfigurationRead {
    private let file: VMBundleStateFile<VMConfiguration>
    /// The bytes, `nil` when there is no file; the read's error when there is
    /// one that could not be read.
    private let bytes: Result<Data?, any Error>
    /// What the strict decode of the bytes threw, `nil` when they decoded.
    private let refusal: (any Error)?

    /// The snapshot's network device: its configuration's when that reads,
    /// else what ``JSONDecoder/decodeRepairing(_:from:)`` reads of the bytes,
    /// and `nil` when there are no bytes to read.
    let network: VMCapturedNetwork?
    /// The snapshot's disk images, read the way ``network`` is.
    let diskImages: VMCapturedDiskImages?

    init(of id: UUID, in files: any VMBundleFileReading) {
        let file = VMBundleStateFile.snapshotConfiguration(id: id)
        self.file = file
        bytes = Result { try files.data(atRelativePath: file.relativePath) }
        guard case .success(let data) = bytes else {
            refusal = nil
            network = nil
            diskImages = nil
            return
        }
        do {
            let configuration = try file.decoded(data, in: files)
            network = VMCapturedNetwork(configuration)
            diskImages = VMCapturedDiskImages(configuration)
            refusal = nil
        } catch {
            refusal = error
            let decoder = VMConfiguration.makeJSONDecoder()
            network = data.flatMap { try? decoder.decodeRepairing(VMCapturedNetwork.self, from: $0) }
            diskImages = data.flatMap { try? decoder.decodeRepairing(VMCapturedDiskImages.self, from: $0) }
        }
    }

    /// The file as a strict read refuses it, in the bundle at `bundleURL`;
    /// `nil` when it reads.
    func unreadable(in bundleURL: URL, owner: UnreadableConfigFile.Owner) -> UnreadableConfigFile? {
        switch bytes {
        case .failure(let error):
            file.unreadable(in: bundleURL, owner: owner, .fileUnreadable(error))
        case .success(let data):
            refusal.map { file.unreadable(refusing: data, with: $0, in: bundleURL, owner: owner) }
        }
    }
}

extension VMBundleStateFile where Value == VMHostState {
    /// `host-state.json`, which records all of the host state but
    /// ``VMHostState/local``.
    static var hostState: Self { coded(.hostState, empty: { VMHostState() }, local: \VMHostState.local) }
}

extension VMBundleStateFile where Value == USBAccessoryPairingSet {
    static var usbPairings: Self { coded(.usbPairings) { USBAccessoryPairingSet() } }
}

extension VMBundleStateFile where Value == VMSnapshotManifestRecord {
    /// The manifest as the file records it, without the network device and
    /// disk images each snapshot's own `config.json` holds.
    static var snapshotManifestRecord: Self {
        coded(.snapshotManifest) { VMSnapshotManifestRecord(snapshots: [], currentID: nil) }
    }
}

extension VMBundleStateFile where Value == VMSnapshotManifest {
    /// The manifest, each snapshot carrying the network device and disk
    /// images its own `config.json` records — read through the same access, since the
    /// manifest does not repeat it.
    static var snapshotManifest: Self {
        coded(
            .snapshotManifest, empty: { VMSnapshotManifest() },
            assemble: { record, files in
                assembled(record, reads: record.snapshots.map { VMSnapshotConfigurationRead(of: $0.id, in: files) })
            },
            encode: { $0.record })
    }

    /// `record` with each snapshot carrying the network device and disk images
    /// `reads` — one per snapshot, in order — found in its `config.json`.
    fileprivate static func assembled(
        _ record: VMSnapshotManifestRecord, reads: [VMSnapshotConfigurationRead]
    ) -> VMSnapshotManifest {
        VMSnapshotManifest(
            snapshots: zip(record.snapshots, reads).map {
                VMSnapshot($0, network: $1.network, diskImages: $1.diskImages)
            },
            currentID: record.currentID)
    }
}

/// One bundle's state files, read and written through a
/// ``VMBundleFileAccessing``.
///
/// Any bundle can be read. A write takes ``VMBundle/CommitKey``, so only a
/// ``VMBundle`` writes a bundle it holds; a bundle still being staged is
/// written through ``VMStagedBundle``. A file no read can take is rewritten
/// only by ``repair(_:trashingOriginalWith:)`` and, in a staged copy, by
/// ``VMStagedBundle/arriveHostStateAsCopy()``.
///
/// Every write to a file that exists reads it, applies a change to what the
/// file holds, and replaces it, all under one coordinated write — so a field
/// another process changed since this one last read survives, and a write this
/// process makes is never a copy of stale memory. A snapshot's `config.json`
/// is written once, when the snapshot is captured, under a new identifier, so
/// there is nothing in it to read first.
struct VMBundleFiles: Sendable {
    let url: URL
    fileprivate let access: any VMBundleFileAccessing
    /// The number of the directory every write addresses
    /// (``bound(toFileNumber:)``); `nil` for files no VM is bound to, which a
    /// write takes wherever they are.
    let boundFileNumber: UInt64?
    /// The VM the bundle's `config.json` identified when these files were
    /// read (``VMBundleRead/files``), which the local part of its host state
    /// is kept for whatever becomes of that file; `nil` for files not read
    /// yet, whose writes ask `config.json`.
    private let vmID: UUID?

    init(url: URL, access: any VMBundleFileAccessing) {
        self.init(url: url, access: access, boundFileNumber: nil, vmID: nil)
    }

    private init(url: URL, access: any VMBundleFileAccessing, boundFileNumber: UInt64?, vmID: UUID?) {
        self.url = url
        self.access = access
        self.boundFileNumber = boundFileNumber
        self.vmID = vmID
    }

    /// These files, whose every write addresses the directory `fileNumber`
    /// numbers (``VMBundleIdentity/fileNumber``) — a VM's own, which it is
    /// bound to for life — and refuses whatever other directory is at
    /// ``url`` (``VMBundleNotAtItsPath``). `nil` binds nothing.
    func bound(toFileNumber fileNumber: UInt64?) -> VMBundleFiles {
        VMBundleFiles(url: url, access: access, boundFileNumber: fileNumber, vmID: vmID)
    }

    /// These files, as the bundle of VM `id`.
    private func identified(as id: UUID) -> VMBundleFiles {
        VMBundleFiles(url: url, access: access, boundFileNumber: boundFileNumber, vmID: id)
    }

    /// Whether the directory at ``url`` is the one these files are bound to;
    /// `true` for files bound to none.
    var isAtItsPath: Bool {
        guard let boundFileNumber else { return true }
        return access.fileNumber(ofBundleAt: url) == boundFileNumber
    }

    #if DEBUG
    /// What these files are read and written through.
    var accessForTesting: any VMBundleFileAccessing { access }

    /// `config.json` alone, as the library's read decodes it — for a test
    /// that inspects one file of a bundle whose others it never wrote.
    func readConfigurationForTesting() throws(UnreadableConfigFile) -> VMConfiguration {
        try reading { files throws(UnreadableConfigFile) in
            try VMBundleStateFile.configuration.read(from: files, in: url)
        }
    }
    #endif

    /// These files where the bundle is at `url`, after a rename or a move
    /// within its volume.
    func relocated(to url: URL) -> VMBundleFiles {
        VMBundleFiles(url: url, access: access, boundFileNumber: boundFileNumber, vmID: vmID)
    }

    /// Reads every state file, and every `config.json` a snapshot the
    /// manifest lists was taken under, in one coordinated read.
    ///
    /// Throws when `config.json`, the host state or the manifest cannot be
    /// read: a bundle whose contents are not known cannot be written. A
    /// pairings file or a snapshot's `config.json` that cannot be read is
    /// left in place and listed in ``VMBundleRead/unreadableFiles`` — the
    /// pairings read as none, and every pairings write reads the file first,
    /// so each one fails for as long as it stays that way.
    func read() throws(UnreadableConfigFile) -> VMBundleRead {
        let dateAdded = dateAdded()
        return try reading { files throws(UnreadableConfigFile) in
            try ReadPass(of: self, files: files).read(dateAdded: dateAdded).get()
        }
    }

    /// What one coordinated read of the bundle found: what ``read()``
    /// answers, or what is known of a bundle it refuses.
    enum Survey: Sendable {
        case read(VMBundleRead)
        /// `refusal` is the file ``read()`` throws, `unreadable` every file
        /// ``unreadableFiles()`` lists, and `vmID` the identifier
        /// `config.json` gives the VM as ``readAdmission()`` reads the file —
        /// `nil` when that refuses it.
        case refused(UnreadableConfigFile, unreadable: [UnreadableConfigFile], vmID: UUID?)

        /// Every file of the bundle the read refused, as
        /// ``VMBundleFiles/unreadableFiles()`` lists them.
        var unreadableFiles: [UnreadableConfigFile] {
            switch self {
            case .read(let read): read.unreadableFiles
            case .refused(_, let unreadable, _): unreadable
            }
        }
    }

    /// ``read()``, or what is known of a bundle it refuses, in one coordinated
    /// read that holds no thread while it waits for its grant
    /// (``VMBundleFileAccessing/readingWhenGranted(_:_:)``).
    func survey() async -> Survey {
        let dateAdded = dateAdded()
        let bundle = self
        do {
            return try await access.readingWhenGranted(url) { files in
                let pass = ReadPass(of: bundle, files: files)
                switch pass.read(dateAdded: dateAdded) {
                case .success(let read):
                    return .read(read)
                case .failure(let refusal):
                    let vmID = try? VMBundleStateFile.configuration.admitted(from: files, in: bundle.url).value.id
                    return .refused(refusal, unreadable: pass.unreadable, vmID: vmID)
                }
            }
        } catch {
            let refusal = uncoordinated(error)
            return .refused(refusal, unreadable: [refusal], vmID: nil)
        }
    }

    /// When the bundle was put in the directory holding it
    /// (``VMBundleFileAccessing/dateAdded(ofBundleAt:)``).
    func dateAdded() -> Date? {
        access.dateAdded(ofBundleAt: url)
    }

    /// What a bundle joining the library — an import's source, or the tree an
    /// arrival wrote — holds in its core files, `config.json`, the host state
    /// and the snapshot manifest, in one coordinated read that holds no thread
    /// while it waits for its grant
    /// (``VMBundleFileAccessing/readingWhenGranted(_:_:)``): each as a strict
    /// read takes it or, where that refuses a file each of whose problems has
    /// a repair, as the repair leaves it.
    ///
    /// Throws the file a strict read refuses for a problem with no repair, and
    /// `CancellationError` when the calling task is cancelled while the read
    /// waits. No pairings or snapshot's own `config.json` decide whether the
    /// library makes a VM of a bundle, so none is read.
    @concurrent
    func readAdmission() async throws -> VMBundleAdmission {
        let url = self.url
        let access = access
        let outcome: Result<VMBundleAdmission, UnreadableConfigFile>
        do {
            outcome = try await access.readingWhenGranted(url) { files in
                Result { () throws(UnreadableConfigFile) in
                    let configuration = try VMBundleStateFile.configuration.admitted(from: files, in: url).value
                    let owner = UnreadableConfigFile.Owner.virtualMachine(configuration.name)
                    var hostState = try VMBundleStateFile.hostState.admitted(from: files, in: url, owner: owner)
                        .value
                    hostState.local = access.localHostState(ofVM: configuration.id, inBundleAt: url)
                    let manifest = try VMBundleStateFile.snapshotManifestRecord.admitted(
                        from: files, in: url, owner: owner
                    ).value
                    return VMBundleAdmission(
                        configuration: configuration, hostState: hostState, hasSnapshots: !manifest.snapshots.isEmpty)
                }
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw uncoordinated(error)
        }
        return try outcome.get()
    }

    /// Every one of the bundle's state files, and every `config.json` a
    /// snapshot its manifest lists was taken under, that a read refuses —
    /// read fresh, each through the decode the library's own read takes.
    func unreadableFiles() -> [UnreadableConfigFile] {
        do throws(UnreadableConfigFile) {
            return try reading { files in ReadPass(of: self, files: files).unreadable }
        } catch {
            return [error]
        }
    }

    /// Refuses unless the bundle is still unreadable as `checked`, the file
    /// that kept it out, was found: a bundle read still refuses it, and the
    /// file still holds the bytes the check reported — or still none.
    ///
    /// Throws ``ConfigFileRepairRefusal/readsNow`` for a bundle a read takes,
    /// and ``ConfigFileRepairRefusal/changedSinceCheck`` for one whose file
    /// holds other bytes.
    func confirmUnreadable(as checked: UnreadableConfigFile) throws {
        guard case .bundle(_, let id) = checked.location else {
            assertionFailure("A bundle is kept out only by a file of its own")
            throw ConfigFileRepairRefusal.changedSinceCheck
        }
        try access.reading(url) { files in
            if case .success = ReadPass(of: self, files: files).core {
                throw ConfigFileRepairRefusal.readsNow
            }
            let current = (try? files.data(atRelativePath: id.relativePath)).flatMap { $0 }
            guard current.map(ConfigFileDigest.init(of:)) == checked.checkedDigest else {
                throw ConfigFileRepairRefusal.changedSinceCheck
            }
        }
    }

    /// One attempt at every file a bundle read takes, in the order
    /// ``read()`` needs them, recording each file it could not read.
    private struct ReadPass {
        /// The files no write can do without — or the first of them a read
        /// refused.
        let core:
            Result<
                (configuration: VMConfiguration, hostState: VMHostState, snapshotManifest: VMSnapshotManifest),
                UnreadableConfigFile
            >
        let usbPairings: USBAccessoryPairingSet?
        /// Every file a read refused, in the order it met them.
        let unreadable: [UnreadableConfigFile]
        private let bundle: VMBundleFiles

        init(of bundle: VMBundleFiles, files: any VMBundleFileReading) {
            self.bundle = bundle
            let bundleURL = bundle.url
            var found: [UnreadableConfigFile] = []
            func attempt<Value>(
                _ file: VMBundleStateFile<Value>, owner: UnreadableConfigFile.Owner?
            ) -> Result<Value, UnreadableConfigFile> {
                do throws(UnreadableConfigFile) {
                    return .success(try file.read(from: files, in: bundleURL, owner: owner))
                } catch {
                    found.append(error)
                    return .failure(error)
                }
            }
            let configuration = attempt(.configuration, owner: nil)
            let vmName =
                (try? configuration.get().name) ?? found.first?.owner.title ?? bundleURL.lastPathComponent
            let owner = UnreadableConfigFile.Owner.virtualMachine(vmName)
            // The local part is kept for the VM the configuration identifies,
            // so it is read only once that has read.
            let hostState = attempt(.hostState, owner: owner).map { recorded in
                guard let id = try? configuration.get().id else { return recorded }
                var hostState = recorded
                hostState.local = bundle.access.localHostState(ofVM: id, inBundleAt: bundleURL)
                return hostState
            }
            let manifestRecord = attempt(.snapshotManifestRecord, owner: owner)
            usbPairings = try? attempt(.usbPairings, owner: owner).get()
            // Each snapshot's `config.json` is read once, for what the manifest
            // carries of it and whether the file reads.
            let snapshotManifest = manifestRecord.map { record in
                let reads = record.snapshots.map { snapshot in
                    let read = VMSnapshotConfigurationRead(of: snapshot.id, in: files)
                    if let unreadable = read.unreadable(
                        in: bundleURL, owner: .snapshot(vm: vmName, snapshot: snapshot.name))
                    {
                        found.append(unreadable)
                    }
                    return read
                }
                return VMBundleStateFile<VMSnapshotManifest>.assembled(record, reads: reads)
            }
            core = configuration.flatMap { configuration in
                hostState.flatMap { hostState in
                    snapshotManifest.map { (configuration, hostState, $0) }
                }
            }
            unreadable = found
        }

        /// What ``VMBundleFiles/read()`` answers from this pass, or the first
        /// core file it refused.
        func read(dateAdded: Date?) -> Result<VMBundleRead, UnreadableConfigFile> {
            core.map { core in
                VMBundleRead(
                    files: bundle.identified(as: core.configuration.id), configuration: core.configuration,
                    hostState: core.hostState,
                    snapshotManifest: core.snapshotManifest, usbPairings: usbPairings ?? USBAccessoryPairingSet(),
                    unreadableFiles: unreadable, dateAdded: dateAdded)
            }
        }
    }

    /// `body` under a coordinated read, a read that cannot be coordinated
    /// thrown as an unreadable `config.json`.
    private func reading<T>(
        _ body: (any VMBundleFileReading) throws(UnreadableConfigFile) -> T
    ) throws(UnreadableConfigFile) -> T {
        do {
            let outcome = try access.reading(url) { files -> Result<T, UnreadableConfigFile> in
                do throws(UnreadableConfigFile) {
                    return .success(try body(files))
                } catch {
                    return .failure(error)
                }
            }
            return try outcome.get()
        } catch let unreadable as UnreadableConfigFile {
            throw unreadable
        } catch {
            throw uncoordinated(error)
        }
    }

    /// A read that could not be coordinated, as the unreadable `config.json`
    /// it is reported as.
    private func uncoordinated(_ error: any Error) -> UnreadableConfigFile {
        UnreadableConfigFile(
            location: .bundle(url, .configuration),
            owner: .virtualMachine(url.lastPathComponent),
            problems: [ConfigProblem(path: nil, issue: .fileUnreadable(error))])
    }

    /// Takes the run lock on the bundle directory without waiting — `nil` when
    /// another holder has it (``VMBundleFileAccessing/lockBundle(at:)``).
    func lockRun() throws -> (any VMBundleLockHolder)? {
        try access.lockBundle(at: url)
    }

    /// Whether another copy of Kernova holds the bundle directory's run lock
    /// (``VMBundleFileAccessing/isBundleLockedElsewhere(at:)``); asked only
    /// while this copy holds none.
    ///
    /// A directory that cannot be opened reads as not held: the lock attempt
    /// that admits any operation opens it again and throws why.
    func isRunLockedElsewhere() -> Bool {
        (try? access.isBundleLockedElsewhere(at: url)) ?? false
    }

    /// Arms a watch on the bundle directory that calls `released`, on any
    /// thread, each time a holder lets go of a lock on it
    /// (``VMBundleFileAccessing/watchBundleLockReleases(at:_:)``).
    ///
    /// - Throws: why the directory could not be opened.
    func watchLockReleases(_ released: @escaping @Sendable () -> Void) throws -> any VMBundleLockReleaseWatch {
        try access.watchBundleLockReleases(at: url, released)
    }

    // swiffery:ignore:parameters key - an access token: its type admits the caller
    /// Applies `change` to what `file` holds on disk and replaces the file with
    /// the result, answering the value the file now holds — the commit a
    /// ``VMBundle`` makes, which only it can mint `key` for.
    ///
    /// A change that leaves the value as it was writes nothing. `change` runs
    /// inside the coordinated write, and whatever it throws leaves the file as
    /// it was.
    ///
    /// Unless `holdingRunLock`, a change that moves the value throws
    /// ``VMAdmission/Refusal/heldByAnotherCopy``, leaving the file as it was,
    /// while another copy of Kernova holds the bundle's run lock.
    @discardableResult
    func update<Value>(
        _ file: VMBundleStateFile<Value>, _ key: VMBundle.CommitKey, holdingRunLock: Bool,
        _ change: (inout Value) throws -> Void
    ) throws -> Value {
        try replace(file, refusingAnotherCopysHold: !holdingRunLock, change).value
    }

    // swiffery:ignore:parameters key - an access token: its type admits the caller
    /// Writes the `config.json` of snapshot `id`, taken under `configuration`
    /// — the commit a ``VMBundle`` makes at a capture, which only it can mint
    /// `key` for.
    ///
    /// The identifier is new, so the file is written without being read first.
    /// Unless `holdingRunLock`, throws
    /// ``VMAdmission/Refusal/heldByAnotherCopy``, writing nothing, while
    /// another copy of Kernova holds the bundle's run lock. The snapshot's
    /// directory must exist.
    func createSnapshotConfiguration(
        _ configuration: VMConfiguration, id: UUID, _ key: VMBundle.CommitKey, holdingRunLock: Bool
    ) throws {
        let file = VMBundleStateFile.snapshotConfiguration(id: id)
        try access.writing(url, VMBundleFileWriteKey()) { files in
            guard isAtItsPath else { throw VMBundleNotAtItsPath(url: url) }
            if !holdingRunLock, try access.isBundleLockedElsewhere(at: url) {
                throw VMAdmissionRefusal(refusal: .heldByAnotherCopy)
            }
            try files.replace(atRelativePath: file.relativePath, with: file.encode(configuration))
        }
    }

    /// The configuration snapshot `id` was taken under, as the bundle's state
    /// file read takes it; `owner` names the file should it be unreadable.
    func snapshotConfiguration(
        id: UUID, owner: UnreadableConfigFile.Owner
    ) throws(UnreadableConfigFile) -> VMConfiguration {
        try reading { files throws(UnreadableConfigFile) in
            try VMBundleStateFile.snapshotConfiguration(id: id).read(from: files, in: url, owner: owner)
        }
    }

    /// ``update(_:_:holdingRunLock:_:)``'s write, for the two writers this
    /// file admits, answering the value the file now holds.
    ///
    /// `repairing` reads the file as ``readAdmission()`` does, and a file a
    /// strict read refuses is written, the refusal answered beside the value.
    fileprivate func replace<Value>(
        _ file: VMBundleStateFile<Value>, refusingAnotherCopysHold: Bool, repairing: Bool = false,
        _ change: (inout Value) throws -> Void
    ) throws -> (value: Value, repaired: UnreadableConfigFile?) {
        try access.writing(url, VMBundleFileWriteKey()) { files in
            // Inside the coordinated write, so no other coordinated writer
            // can put another directory here between the check and the write.
            guard isAtItsPath else { throw VMBundleNotAtItsPath(url: url) }
            var (current, refusal) =
                repairing ? try file.admitted(from: files, in: url) : (try file.read(from: files, in: url), nil)
            let vm = file.local == nil ? nil : identifiedVM(in: files)
            if let local = file.local, let vm {
                current[keyPath: local] = access.localHostState(ofVM: vm, inBundleAt: url)
            }
            var new = current
            try change(&new)
            guard new != current || refusal != nil else { return (current, nil) }
            // Inside the coordinated write: another copy's bring-up takes the
            // run lock and then reads the bundle, and a read and a write of one
            // bundle exclude each other, so either that read sees this write or
            // this check sees the lock.
            if refusingAnotherCopysHold, try access.isBundleLockedElsewhere(at: url) {
                throw VMAdmissionRefusal(refusal: .heldByAnotherCopy)
            }
            let encoded = try file.encode(new)
            // The local part first, and put back should the file not land,
            // so a write that throws has left both as they were.
            let movedLocal = file.local.flatMap { local in
                new[keyPath: local] == current[keyPath: local]
                    ? nil : (from: current[keyPath: local], to: new[keyPath: local])
            }
            if let movedLocal {
                guard let vm else { throw VMLocalHostStateNotKept(bundleURL: url) }
                try access.keepLocalHostState(movedLocal.to, ofVM: vm, inBundleAt: url)
            }
            do {
                try files.replace(atRelativePath: file.relativePath, with: encoded)
            } catch {
                if let movedLocal, let vm {
                    try? access.keepLocalHostState(movedLocal.from, ofVM: vm, inBundleAt: url)
                }
                throw error
            }
            // What the file holds, not `new`: the encoding keeps dates to the
            // second, so the two can differ.
            var held = try file.value(of: encoded, in: files, bundleURL: url)
            if let local = file.local { held[keyPath: local] = new[keyPath: local] }
            return (held, refusal)
        }
    }

    /// The VM these files are the bundle of: the one they were read as or,
    /// for files not read yet, the one `config.json` identifies as `files`
    /// holds it — `nil` when it identifies none.
    private func identifiedVM(in files: any VMBundleFileReading) -> UUID? {
        struct Identified: Decodable {
            let id: UUID
        }
        if let vmID { return vmID }
        guard let configuration = try? files.data(atRelativePath: VMBundleLayout.configRelativePath) else {
            return nil
        }
        return try? VMConfiguration.makeJSONDecoder().decode(Identified.self, from: configuration).id
    }

    /// Makes each repair the check listed for the state file `id` names —
    /// `checked`, as the check found it — moving what the file held to the
    /// Trash first.
    ///
    /// Decides on what the file holds inside the coordinated write
    /// (``ConfigFileRepair/replacement(for:current:reads:diagnose:)``), and
    /// refuses while any copy of Kernova holds the bundle's run lock — the VM
    /// is in use. A copy of the bytes goes to the Trash before the file is
    /// replaced, in one atomic step, so at no point is the file absent or
    /// half-written, and a failure anywhere leaves it as it was.
    func repair(
        _ id: VMBundleStateFileID, as checked: UnreadableConfigFile,
        trashingOriginalWith fileSystem: any FileSystemOperating
    ) throws -> ConfigFileRepair {
        switch id {
        case .configuration: try repair(VMBundleStateFile.configuration, checked, fileSystem)
        case .hostState: try repair(VMBundleStateFile.hostState, checked, fileSystem)
        case .snapshotManifest: try repair(VMBundleStateFile.snapshotManifest, checked, fileSystem)
        case .usbPairings: try repair(VMBundleStateFile.usbPairings, checked, fileSystem)
        case .snapshotConfiguration(let snapshot):
            try repair(VMBundleStateFile.snapshotConfiguration(id: snapshot), checked, fileSystem)
        }
    }

    private func repair<Value>(
        _ file: VMBundleStateFile<Value>, _ checked: UnreadableConfigFile,
        _ fileSystem: any FileSystemOperating
    ) throws -> ConfigFileRepair {
        try access.writing(url, VMBundleFileWriteKey()) { files in
            let current = try files.data(atRelativePath: file.relativePath)
            guard
                let replacement = try ConfigFileRepair.replacement(
                    for: checked, current: current,
                    reads: { (try? file.value(of: $0, in: files, bundleURL: url)) != nil },
                    diagnose: file.diagnose)
            else { return .alreadyReadable }
            if try access.isBundleLockedElsewhere(at: url) {
                throw ConfigFileRepairRefusal.inUse
            }
            try ConfigFileRepair.moveOriginalToTrash(
                replacement.original, named: checked.trashedOriginalName, using: fileSystem)
            try files.replace(atRelativePath: file.relativePath, with: replacement.repaired)
            return .repaired
        }
    }
}

/// A write of local host state (``VMLocalHostState``) refused because this
/// Mac can keep none for the bundle: no `config.json` says which VM it is, or
/// its volume numbers no directory.
struct VMLocalHostStateNotKept: LocalizedError {
    let bundleURL: URL

    var errorDescription: String? {
        "Kernova couldn\u{2019}t keep this Mac\u{2019}s settings for "
            + "\u{201C}\(bundleURL.lastPathComponent)\u{201D}."
    }
}

/// A write refused because the directory at a VM's bundle path is no longer
/// the one the VM was read from (``VMBundleFiles/bound(toFileNumber:)``): it
/// was replaced, or moved away.
struct VMBundleNotAtItsPath: LocalizedError, Equatable {
    let url: URL

    var errorDescription: String? {
        "The bundle this virtual machine was read from is no longer at \u{201C}\(url.lastPathComponent)\u{201D} "
            + "in the VMs folder, so Kernova didn\u{2019}t write to it."
    }
}

/// A bundle a create, clone or import is still writing: a path minted fresh
/// under the hidden staging directory, which no library listing admits, so no
/// ``VMBundle`` holds it and no permit governs its state files.
///
/// Minted only by ``mint(in:)``, so a registered VM's bundle is never one.
struct VMStagedBundle: Sendable {
    private let files: VMBundleFiles

    private init(url: URL, access: any VMBundleFileAccessing) {
        files = VMBundleFiles(url: url, access: access)
    }

    /// A staged path no write has used, under `storage`'s staging directory.
    static func mint(in storage: any VMStorageProviding) throws -> VMStagedBundle {
        VMStagedBundle(url: try storage.makeStagedBundleURL(), access: storage.bundleFiles)
    }

    var url: URL { files.url }

    var layout: VMBundleLayout { VMBundleLayout(bundleURL: url) }

    /// Writes the bundle's first `config.json`.
    func writeInitial(_ configuration: VMConfiguration) throws {
        let data = try VMBundleStateFile.configuration.encode(configuration)
        try files.access.writing(url, VMBundleFileWriteKey()) {
            try $0.replace(atRelativePath: VMBundleStateFile.configuration.relativePath, with: data)
        }
    }

    /// Applies `change` to what `file` holds, as
    /// ``VMBundleFiles/update(_:_:holdingRunLock:_:)`` does for a held bundle —
    /// which no other copy of Kernova writes, since it lies under this
    /// process's own staging root.
    @discardableResult
    func update<Value>(_ file: VMBundleStateFile<Value>, _ change: (inout Value) throws -> Void)
        throws -> Value
    {
        try files.replace(file, refusingAnotherCopysHold: false, change).value
    }

    /// Readies the host state a copy brought in as a copy's
    /// (``VMHostState/arriveAsCopy()``) — from what the file holds or, where
    /// a strict read refuses it and every problem has a repair, from the value
    /// the repair makes, which this write puts in its place. Answers that
    /// refusal, `nil` when the file read.
    ///
    /// Only a staged copy is written this way: what the copy came from keeps
    /// its own bytes, and a held bundle's file is repaired by the check alone.
    func arriveHostStateAsCopy() throws -> UnreadableConfigFile? {
        try files.replace(.hostState, refusingAnotherCopysHold: false, repairing: true) { $0.arriveAsCopy() }
            .repaired
    }

    #if DEBUG
    /// Writes to `url` as a writer no permit governs — a fixture laid down
    /// before any ``VMBundle`` holds the bundle, or another process's write.
    static func fixtureForTesting(at url: URL, access: any VMBundleFileAccessing) -> VMStagedBundle {
        VMStagedBundle(url: url, access: access)
    }
    #endif
}

/// What ``VMBundleFileAccessing/writing(_:_:_:)`` asks for, so only this
/// file — a ``VMBundle``'s commits through ``VMBundleFiles/update(_:_:holdingRunLock:_:)``,
/// a repair, and a ``VMStagedBundle``'s writes — replaces a bundle's state
/// file: the initializer is `fileprivate`, which `@testable import` does not
/// open, and the key is passed `borrowing`, so no conformer can keep one.
package struct VMBundleFileWriteKey: ~Copyable {
    fileprivate init() {}
}

/// What ``VMBundleFiles/readAdmission()`` found of a bundle joining the
/// library.
struct VMBundleAdmission: Sendable {
    let configuration: VMConfiguration
    let hostState: VMHostState
    let hasSnapshots: Bool
}

/// What one ``VMBundleFiles/read()`` found — the only thing a ``VMBundle`` is
/// built from, so a bundle's committed values always came off disk.
struct VMBundleRead: Sendable {
    let files: VMBundleFiles
    let configuration: VMConfiguration
    let hostState: VMHostState
    let snapshotManifest: VMSnapshotManifest
    let usbPairings: USBAccessoryPairingSet
    /// The bundle's files the read left in place because it could not read
    /// them — the pairings, which then read as none, and snapshots'
    /// configurations.
    let unreadableFiles: [UnreadableConfigFile]
    /// When the bundle was put in the directory holding it
    /// (``VMBundleFileAccessing/dateAdded(ofBundleAt:)``).
    let dateAdded: Date?

    fileprivate init(
        files: VMBundleFiles, configuration: VMConfiguration, hostState: VMHostState,
        snapshotManifest: VMSnapshotManifest, usbPairings: USBAccessoryPairingSet,
        unreadableFiles: [UnreadableConfigFile], dateAdded: Date?
    ) {
        self.files = files
        self.configuration = configuration
        self.hostState = hostState
        self.snapshotManifest = snapshotManifest
        self.usbPairings = usbPairings
        self.unreadableFiles = unreadableFiles
        self.dateAdded = dateAdded
    }
}
