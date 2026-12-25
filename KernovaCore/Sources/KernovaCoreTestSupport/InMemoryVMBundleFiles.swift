import Foundation
import KernovaTestSupport
import Synchronization

@testable import KernovaCore

/// `VMBundleFileAccessing` over an in-memory file map per bundle URL, with
/// read and replace counts and injected failures per bundle-relative path.
///
/// A bundle it holds nothing for is read and written on disk through
/// ``CoordinatedBundleFileAccess``, so a bundle a test really copies — an
/// import's — behaves as it does in production.
///
/// ``forward(to:)`` hands every bundle this store holds to another store and
/// makes this one a pass-through to it: how a fixture VM built over its own
/// store is registered with a library whose storage owns another.
///
/// Every bundle's run lock is held in memory, keyed by the bundle URL and
/// re-keyed by ``moveBundle(from:to:)`` as a rename carries the real one;
/// ``holdElsewhere(_:)`` stands in for another copy of Kernova holding it.
/// Letting go of a lock — this copy's holder going, or
/// ``releaseElsewhere(_:)`` — calls every watch armed on its bundle, as the
/// kernel's release event does.
///
/// Lock-based because the protocol is `Sendable` and the library reads bundles
/// from detached tasks.
final class InMemoryVMBundleFiles: VMBundleFileAccessing {
    private struct BundlePath: Hashable {
        let bundle: URL
        let relativePath: String
    }

    private struct State {
        var bundles: [URL: [String: Data]] = [:]
        /// What a Mac keeps of each bundle's host state apart from its files
        /// (``VMLocalHostState``), which goes where the bundle goes and into
        /// no copy of its files.
        var localHostStates: [URL: VMLocalHostState] = [:]
        var replaceCounts: [String: Int] = [:]
        var readCounts: [String: Int] = [:]
        var replaceErrors: [String: any Error] = [:]
        var unreadable: Set<BundlePath> = []
        var target: InMemoryVMBundleFiles?
        var lockedElsewhere: Set<URL> = []
        var lockedByThisCopy: Set<URL> = []
        var lockErrors: [URL: any Error] = [:]
        var datesAdded: [URL: Date] = [:]
        /// Which bundle each live holder locks, re-keyed with its bundle.
        var holders: [UUID: URL] = [:]
        /// The watches armed on each bundle's locks, re-keyed with it.
        var watches: [UUID: (bundle: URL, released: @Sendable () -> Void)] = [:]
        /// The bundles whose granted reads hold their answer back
        /// (``holdReadAnswers(at:)``).
        var answerHolds: [URL: ReadAnswerHold] = [:]

        mutating func read(_ relativePath: String, in bundle: URL) throws -> Data? {
            readCounts[relativePath, default: 0] += 1
            if unreadable.contains(BundlePath(bundle: bundle, relativePath: relativePath)) {
                throw CocoaError(.fileReadCorruptFile)
            }
            return bundles[bundle]?[relativePath]
        }

        /// What each watch armed on `bundle` calls.
        func watches(of bundle: URL) -> [@Sendable () -> Void] {
            watches.values.filter { $0.bundle == bundle }.map(\.released)
        }

        mutating func replace(_ relativePath: String, in bundle: URL, with data: Data) throws {
            if let error = replaceErrors[relativePath] { throw error }
            bundles[bundle, default: [:]][relativePath] = data
            replaceCounts[relativePath, default: 0] += 1
        }
    }

    private let state = Mutex(State())
    /// Held across each `reading` or `writing` body, so no access sees another
    /// part-way.
    private let access = NSLock()
    private let disk = CoordinatedBundleFileAccess()

    private static func key(_ url: URL) -> URL { url.standardizedFileURL }

    /// The store every call forwards to once ``forward(to:)`` has run.
    private var target: InMemoryVMBundleFiles? { state.withLock { $0.target } }

    // MARK: - Accounting

    /// How many replaces of `relativePath` landed, across every bundle.
    func replaceCount(of relativePath: String) -> Int {
        if let target { return target.replaceCount(of: relativePath) }
        return state.withLock { $0.replaceCounts[relativePath, default: 0] }
    }

    /// How many reads of `relativePath` an access made, across every bundle.
    func readCount(of relativePath: String) -> Int {
        if let target { return target.readCount(of: relativePath) }
        return state.withLock { $0.readCounts[relativePath, default: 0] }
    }

    /// Thrown by every later replace of `relativePath`, in every bundle; `nil`
    /// clears it.
    func setReplaceError(_ error: (any Error)?, for relativePath: String) {
        if let target { return target.setReplaceError(error, for: relativePath) }
        state.withLock { $0.replaceErrors[relativePath] = error }
    }

    /// Makes `relativePath` in the bundle at `url` read as present but
    /// unreadable, or readable again.
    func setUnreadable(_ isUnreadable: Bool, relativePath: String, at url: URL) {
        if let target { return target.setUnreadable(isUnreadable, relativePath: relativePath, at: url) }
        let path = BundlePath(bundle: Self.key(url), relativePath: relativePath)
        state.withLock {
            if isUnreadable { $0.unreadable.insert(path) } else { $0.unreadable.remove(path) }
        }
    }

    // MARK: - Raw files

    /// The bytes `relativePath` holds in the bundle at `url`, `nil` when absent.
    func data(atRelativePath relativePath: String, in url: URL) -> Data? {
        if let target { return target.data(atRelativePath: relativePath, in: url) }
        return state.withLock { $0.bundles[Self.key(url)]?[relativePath] }
    }

    /// Puts `data` at `relativePath` in the bundle at `url` as though it were
    /// already there, counting nothing; `nil` removes the file. Either way the
    /// store holds the bundle from then on, so it is no longer read on disk.
    func setData(_ data: Data?, atRelativePath relativePath: String, in url: URL) {
        if let target { return target.setData(data, atRelativePath: relativePath, in: url) }
        state.withLock { $0.bundles[Self.key(url), default: [:]][relativePath] = data }
    }

    /// Every bundle this store holds a file for.
    var bundleURLs: [URL] {
        if let target { return target.bundleURLs }
        return state.withLock { Array($0.bundles.keys) }
    }

    /// A new store holding a copy of every file this one holds, taken in one
    /// hold, so reads from it never see a seed or a write part-way.
    func snapshot() -> InMemoryVMBundleFiles {
        if let target { return target.snapshot() }
        let (bundles, localHostStates) = state.withLock { ($0.bundles, $0.localHostStates) }
        let copy = InMemoryVMBundleFiles()
        copy.state.withLock {
            $0.bundles = bundles
            $0.localHostStates = localHostStates
        }
        return copy
    }

    func holds(_ url: URL) -> Bool {
        if let target { return target.holds(url) }
        return state.withLock { $0.bundles[Self.key(url)] != nil }
    }

    /// Copies every file this store holds at or under each of `relativePaths`
    /// in the bundle at `source` to the same path in the bundle at
    /// `destination`, as a clone copies those paths on disk.
    func copyFiles(_ relativePaths: [String], from source: URL, to destination: URL) {
        if let target { return target.copyFiles(relativePaths, from: source, to: destination) }
        state.withLock { state in
            guard let files = state.bundles[Self.key(source)] else { return }
            for (path, data) in files
            where relativePaths.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
                state.bundles[Self.key(destination), default: [:]][path] = data
            }
        }
    }

    /// Re-keys everything held at `source` to `destination`, its run lock
    /// included, as a rename of the bundle directory would.
    func moveBundle(from source: URL, to destination: URL) {
        if let target { return target.moveBundle(from: source, to: destination) }
        state.withLock {
            if $0.lockedByThisCopy.remove(Self.key(source)) != nil {
                $0.lockedByThisCopy.insert(Self.key(destination))
                for (id, url) in $0.holders where url == Self.key(source) {
                    $0.holders[id] = Self.key(destination)
                }
            }
            if $0.lockedElsewhere.remove(Self.key(source)) != nil {
                $0.lockedElsewhere.insert(Self.key(destination))
            }
            for (id, watch) in $0.watches where watch.bundle == Self.key(source) {
                $0.watches[id] = (Self.key(destination), watch.released)
            }
            if let added = $0.datesAdded.removeValue(forKey: Self.key(source)) {
                $0.datesAdded[Self.key(destination)] = added
            }
            if let local = $0.localHostStates.removeValue(forKey: Self.key(source)) {
                $0.localHostStates[Self.key(destination)] = local
            }
            guard let files = $0.bundles.removeValue(forKey: Self.key(source)) else { return }
            $0.bundles[Self.key(destination)] = files
        }
    }

    /// Makes `date` the one the bundle at `url` was added to its directory
    /// on, as the file system would answer; `nil`, a volume that keeps none.
    func setDateAdded(_ date: Date?, at url: URL) {
        if let target { return target.setDateAdded(date, at: url) }
        state.withLock { $0.datesAdded[Self.key(url)] = date }
    }

    // MARK: - Run lock

    /// Marks the bundle at `url` as one another copy of Kernova holds: every
    /// lock attempt on it is refused until ``releaseElsewhere(_:)``.
    func holdElsewhere(_ url: URL) {
        if let target { return target.holdElsewhere(url) }
        state.withLock { _ = $0.lockedElsewhere.insert(Self.key(url)) }
    }

    /// Ends the hold ``holdElsewhere(_:)`` stood for, calling every watch
    /// armed on the bundle at `url`.
    func releaseElsewhere(_ url: URL) {
        if let target { return target.releaseElsewhere(url) }
        let released = state.withLock { state -> [@Sendable () -> Void] in
            guard state.lockedElsewhere.remove(Self.key(url)) != nil else { return [] }
            return state.watches(of: Self.key(url))
        }
        for watch in released { watch() }
    }

    /// Thrown by every later lock attempt on the bundle at `url`, as opening a
    /// directory that has gone would; `nil` clears it.
    func setLockError(_ error: (any Error)?, at url: URL) {
        if let target { return target.setLockError(error, at: url) }
        state.withLock { $0.lockErrors[Self.key(url)] = error }
    }

    /// Whether this copy holds the run lock on the bundle at `url` right now.
    func isLockedByThisCopy(_ url: URL) -> Bool {
        if let target { return target.isLockedByThisCopy(url) }
        return state.withLock { $0.lockedByThisCopy.contains(Self.key(url)) }
    }

    /// Every bundle this copy holds the run lock on right now.
    var bundlesLockedByThisCopy: Set<URL> {
        if let target { return target.bundlesLockedByThisCopy }
        return state.withLock { $0.lockedByThisCopy }
    }

    /// What holds one bundle's run lock, releasing it as it goes — under
    /// whatever URL a rename has carried it to since.
    private final class Holder: Sendable {
        let store: InMemoryVMBundleFiles
        let id: UUID

        init(store: InMemoryVMBundleFiles, id: UUID) {
            self.store = store
            self.id = id
        }

        deinit {
            store.releaseHolder(id)
        }
    }

    fileprivate func releaseHolder(_ id: UUID) {
        let released = state.withLock { state -> [@Sendable () -> Void] in
            guard let url = state.holders.removeValue(forKey: id) else { return [] }
            state.lockedByThisCopy.remove(url)
            return state.watches(of: url)
        }
        for watch in released { watch() }
    }

    /// What keeps one watch armed, disarming it as it goes.
    private final class Watch: Sendable {
        let store: InMemoryVMBundleFiles
        let id: UUID

        init(store: InMemoryVMBundleFiles, id: UUID) {
            self.store = store
            self.id = id
        }

        deinit {
            store.state.withLock { _ = $0.watches.removeValue(forKey: id) }
        }
    }

    func removeBundle(at url: URL) {
        if let target { return target.removeBundle(at: url) }
        state.withLock {
            $0.bundles.removeValue(forKey: Self.key(url))
            $0.localHostStates.removeValue(forKey: Self.key(url))
            $0.datesAdded.removeValue(forKey: Self.key(url))
        }
    }

    /// Moves every bundle this store holds into `other` and forwards every
    /// later call there.
    func forward(to other: InMemoryVMBundleFiles) {
        guard other !== self else { return }
        state.withLock { state in
            for (url, files) in state.bundles {
                for (path, data) in files { other.setData(data, atRelativePath: path, in: url) }
            }
            for (url, date) in state.datesAdded { other.setDateAdded(date, at: url) }
            for (url, local) in state.localHostStates { other.setLocalHostState(local, at: url) }
            state.bundles.removeAll()
            state.localHostStates.removeAll()
            state.datesAdded.removeAll()
            state.target = other
        }
    }

    // MARK: - Typed seeding

    /// Seeds the bundle at `url` with the four state files, as though a
    /// bundle already held them; `nil` leaves a sidecar absent. Seeding a
    /// manifest also seeds each snapshot's `config.json` stub carrying its
    /// MAC address, which is where the manifest's decode reads it from.
    func seed(
        _ configuration: VMConfiguration, hostState: VMHostState? = nil,
        snapshots: VMSnapshotManifest? = nil, pairings: USBAccessoryPairingSet? = nil,
        at url: URL
    ) {
        setConfiguration(configuration, at: url)
        if let hostState { setHostState(hostState, at: url) }
        if let snapshots { setManifest(snapshots, at: url) }
        if let pairings { setPairings(pairings, at: url) }
    }

    func setConfiguration(_ configuration: VMConfiguration, at url: URL) {
        setData(Self.encode(configuration), atRelativePath: VMBundleLayout.configRelativePath, in: url)
    }

    func setHostState(_ hostState: VMHostState, at url: URL) {
        setData(Self.encode(hostState), atRelativePath: VMBundleLayout.hostStateRelativePath, in: url)
        setLocalHostState(hostState.local, at: url)
    }

    private func setLocalHostState(_ local: VMLocalHostState, at url: URL) {
        if let target { return target.setLocalHostState(local, at: url) }
        state.withLock { $0.localHostStates[Self.key(url)] = local }
    }

    func setPairings(_ pairings: USBAccessoryPairingSet, at url: URL) {
        setData(Self.encode(pairings), atRelativePath: VMBundleLayout.usbPairingsRelativePath, in: url)
    }

    func setManifest(_ manifest: VMSnapshotManifest, at url: URL) {
        setManifestRecord(manifest.record, at: url)
        // Each snapshot's own `config.json` carries the network device and
        // disk images the manifest's reader takes from it.
        for snapshot in manifest.snapshots where snapshot.network != nil || snapshot.diskImages != nil {
            setData(
                Self.encode(CapturedParts(network: snapshot.network, diskImages: snapshot.diskImages)),
                atRelativePath: VMBundleLayout.snapshotConfigRelativePath(id: snapshot.id), in: url)
        }
    }

    /// Writes `record` as the manifest file of the bundle at `url`.
    func setManifestRecord(_ record: VMSnapshotManifestRecord, at url: URL) {
        setData(Self.encode(record), atRelativePath: VMBundleLayout.snapshotManifestRelativePath, in: url)
    }

    /// What a snapshot's `config.json` holds of its network device and disk
    /// images, as one JSON object.
    private struct CapturedParts: Encodable {
        let network: VMCapturedNetwork?
        let diskImages: VMCapturedDiskImages?

        func encode(to encoder: any Encoder) throws {
            try network?.encode(to: encoder)
            try diskImages?.encode(to: encoder)
        }
    }

    /// Writes snapshot `id`'s own `config.json` into a bundle this store holds,
    /// as a capture's preparation does; a bundle it does not hold is left
    /// alone.
    func setSnapshotConfiguration(_ configuration: VMConfiguration, id: UUID, at url: URL) {
        guard holds(url) else { return }
        setData(
            Self.encode(configuration),
            atRelativePath: VMBundleLayout.snapshotConfigRelativePath(id: id), in: url)
    }

    // MARK: - Typed reads

    func configuration(at url: URL) -> VMConfiguration? {
        guard holds(url) else { return nil }
        return try? VMBundleFiles(url: url, access: self).readConfigurationForTesting()
    }

    /// What the bundle's four files hold, read the way the library reads them;
    /// `nil` when the store holds no readable bundle there.
    func read(at url: URL) -> VMBundleRead? {
        guard holds(url) else { return nil }
        return try? VMBundleFiles(url: url, access: self).read()
    }

    func hostState(at url: URL) -> VMHostState? { read(at: url)?.hostState }
    func manifest(at url: URL) -> VMSnapshotManifest? { read(at: url)?.snapshotManifest }

    private static func encode<Value: Encodable>(_ value: Value) -> Data {
        do {
            return try VMConfiguration.makeJSONEncoder().encode(value)
        } catch {
            preconditionFailure("A test seed could not be encoded: \(error)")
        }
    }

    // MARK: - VMBundleFileAccessing

    func lockBundle(at bundleURL: URL) throws -> (any VMBundleLockHolder)? {
        if let target { return try target.lockBundle(at: bundleURL) }
        let key = Self.key(bundleURL)
        let id: UUID? = try state.withLock { state in
            if let error = state.lockErrors[key] { throw error }
            guard !state.lockedElsewhere.contains(key), state.lockedByThisCopy.insert(key).inserted
            else { return nil }
            let id = UUID()
            state.holders[id] = key
            return id
        }
        return id.map { Holder(store: self, id: $0) }
    }

    func isBundleLockedElsewhere(at bundleURL: URL) throws -> Bool {
        if let target { return try target.isBundleLockedElsewhere(at: bundleURL) }
        let key = Self.key(bundleURL)
        return state.withLock { $0.lockedElsewhere.contains(key) || $0.lockedByThisCopy.contains(key) }
    }

    /// Throws what ``setLockError(_:at:)`` set for the bundle, as opening a
    /// directory that has gone would.
    func watchBundleLockReleases(
        at bundleURL: URL, _ released: @escaping @Sendable () -> Void
    ) throws -> any VMBundleLockReleaseWatch {
        if let target { return try target.watchBundleLockReleases(at: bundleURL, released) }
        let key = Self.key(bundleURL)
        let id = UUID()
        try state.withLock { state in
            if let error = state.lockErrors[key] { throw error }
            state.watches[id] = (key, released)
        }
        return Watch(store: self, id: id)
    }

    /// What ``setDateAdded(_:at:)`` set for a bundle this store holds,
    /// `nil` when nothing did; the file system's answer for any other.
    func dateAdded(ofBundleAt bundleURL: URL) -> Date? {
        if let target { return target.dateAdded(ofBundleAt: bundleURL) }
        guard holds(bundleURL) else { return disk.dateAdded(ofBundleAt: bundleURL) }
        return state.withLock { $0.datesAdded[Self.key(bundleURL)] }
    }

    /// `nil` for a bundle this store holds, which no volume numbers; the file
    /// system's answer for any other.
    func fileNumber(ofBundleAt bundleURL: URL) -> UInt64? {
        if let target { return target.fileNumber(ofBundleAt: bundleURL) }
        guard holds(bundleURL) else { return disk.fileNumber(ofBundleAt: bundleURL) }
        return nil
    }

    func localHostState(ofVM id: UUID, inBundleAt bundleURL: URL) -> VMLocalHostState {
        if let target { return target.localHostState(ofVM: id, inBundleAt: bundleURL) }
        guard holds(bundleURL) else { return disk.localHostState(ofVM: id, inBundleAt: bundleURL) }
        return state.withLock { $0.localHostStates[Self.key(bundleURL)] ?? VMLocalHostState() }
    }

    func keepLocalHostState(_ state: VMLocalHostState, ofVM id: UUID, inBundleAt bundleURL: URL) throws {
        if let target { return try target.keepLocalHostState(state, ofVM: id, inBundleAt: bundleURL) }
        guard holds(bundleURL) else {
            return try disk.keepLocalHostState(state, ofVM: id, inBundleAt: bundleURL)
        }
        setLocalHostState(state, at: bundleURL)
    }

    func reading<T>(_ bundleURL: URL, _ body: (any VMBundleFileReading) throws -> T) throws -> T {
        if let target { return try target.reading(bundleURL, body) }
        guard holds(bundleURL) else { return try disk.reading(bundleURL, body) }
        return try access.withLock { try body(Handle(store: self, bundle: Self.key(bundleURL))) }
    }

    func readingWhenGranted<T: Sendable>(
        _ bundleURL: URL, _ body: @escaping @Sendable (any VMBundleFileReading) throws -> T
    ) async throws -> T {
        if let target { return try await target.readingWhenGranted(bundleURL, body) }
        guard holds(bundleURL) else { return try await disk.readingWhenGranted(bundleURL, body) }
        let answer = Result { try access.withLock { try body(Handle(store: self, bundle: Self.key(bundleURL))) } }
        if let hold = state.withLock({ $0.answerHolds[Self.key(bundleURL)] }) { await hold.park() }
        return try answer.get()
    }

    /// Holds back the answer of every later granted read of the bundle at
    /// `url` — the read itself runs at once, as a granted coordinated read
    /// does — until the hold is released: a read whose files were read before
    /// whatever the test does next, and whose answer lands after it.
    func holdReadAnswers(at url: URL) -> ReadAnswerHold {
        if let target { return target.holdReadAnswers(at: url) }
        let hold = ReadAnswerHold()
        state.withLock { $0.answerHolds[Self.key(url)] = hold }
        return hold
    }

    func writing<T>(
        _ bundleURL: URL, _ key: borrowing VMBundleFileWriteKey,
        _ body: (any VMBundleFileWriting) throws -> T
    ) throws -> T {
        if let target { return try target.writing(bundleURL, key, body) }
        guard holds(bundleURL) else { return try disk.writing(bundleURL, key, body) }
        return try access.withLock { try body(Handle(store: self, bundle: Self.key(bundleURL))) }
    }

    private struct Handle: VMBundleFileWriting {
        let store: InMemoryVMBundleFiles
        let bundle: URL

        func data(atRelativePath relativePath: String) throws -> Data? {
            try store.state.withLock { try $0.read(relativePath, in: bundle) }
        }

        func replace(atRelativePath relativePath: String, with data: Data) throws {
            try store.state.withLock { try $0.replace(relativePath, in: bundle, with: data) }
        }
    }
}

/// The answers of the granted reads of one bundle, held back until
/// ``release()`` (``InMemoryVMBundleFiles/holdReadAnswers(at:)``).
final class ReadAnswerHold: Sendable {
    private let state = Mutex((held: 0, released: false))
    private let changed = AsyncGate()
    private let waits = OffTaskWaits()

    /// How many reads have read their files and hold their answer.
    var heldCount: Int { state.withLock { $0.held } }

    /// Returns once a read holds its answer here.
    func awaitHeld() async throws {
        try await changed.wait(named: "a read holding its answer") { self.heldCount > 0 }
    }

    /// Lets every held answer, and every later one, through.
    func release() {
        state.withLock { $0.released = true }
        changed.notify()
    }

    fileprivate func park() async {
        state.withLock { $0.held += 1 }
        changed.notify()
        _ = await waits.run {
            try await self.changed.wait(named: "the test's release of a held read") {
                self.state.withLock { $0.released }
            }
        }
    }
}
