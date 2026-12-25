import Foundation
import KernovaKit
import KernovaStaging

/// ``VMBundleFileAccessing`` over the real files, coordinated with
/// `NSFileCoordinator` on the bundle directory.
///
/// Every Kernova process coordinates on the same directory URL, so two copies
/// editing one VM exclude each other whether or not the `.kernova` type is
/// registered: coordination crosses processes and the App Sandbox
/// (`docs/research/2026-09-24-file-coordination-rename-and-flock.md`).
///
/// Registers no file presenter: a presenter on a package makes every later
/// coordinated access to it wait about half a second, and one that never
/// answers stalls other processes' writes (same note).
struct CoordinatedBundleFileAccess: VMBundleFileAccessing {
    /// Where this Mac keeps what of a bundle's host state its files do not
    /// hold (``VMLocalHostState``).
    let preferences: AppPreferences

    func lockBundle(at bundleURL: URL) throws -> (any VMBundleLockHolder)? {
        try ExclusiveFileLock.tryAcquire(at: bundleURL)
    }

    func isBundleLockedElsewhere(at bundleURL: URL) throws -> Bool {
        try ExclusiveFileLock.isHeld(at: bundleURL)
    }

    func watchBundleLockReleases(
        at bundleURL: URL, _ released: @escaping @Sendable () -> Void
    ) throws -> any VMBundleLockReleaseWatch {
        try FileSystemObjectWatch(at: bundleURL, events: .funlock, handler: released)
    }

    func dateAdded(ofBundleAt bundleURL: URL) -> Date? {
        // A fresh URL, so no value an earlier read cached on it answers.
        let url = URL(fileURLWithPath: bundleURL.path(percentEncoded: false), isDirectory: true)
        return (try? url.resourceValues(forKeys: [.addedToDirectoryDateKey]))?.addedToDirectoryDate
    }

    func fileNumber(ofBundleAt bundleURL: URL) -> UInt64? {
        Self.fileNumber(ofDirectoryAt: bundleURL)
    }

    fileprivate static func fileNumber(ofDirectoryAt directoryURL: URL) -> UInt64? {
        // A fresh URL, so no value an earlier read cached on it answers.
        let url = URL(fileURLWithPath: directoryURL.path(percentEncoded: false), isDirectory: true)
        return (try? url.resourceValues(forKeys: [.fileIdentifierKey]))?.fileIdentifier
    }

    func reading<T>(_ bundleURL: URL, _ body: (any VMBundleFileReading) throws -> T) throws -> T {
        var coordinationError: NSError?
        var result: Result<T, any Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(
            readingItemAt: bundleURL, options: [], error: &coordinationError
        ) { url in
            result = Result { try body(DiskBundleFiles(root: url, preferences: preferences)) }
        }
        return try Self.outcome(result, coordinationError)
    }

    /// Asks through `coordinate(with:queue:byAccessor:)`, which returns at once
    /// and runs the accessor on ``grantQueue`` once the read is granted, so a
    /// wait holds no thread.
    func readingWhenGranted<T: Sendable>(
        _ bundleURL: URL, _ body: @escaping @Sendable (any VMBundleFileReading) throws -> T
    ) async throws -> T {
        let coordinator = PendingCoordination()
        let preferences = preferences
        let intent = NSFileAccessIntent.readingIntent(with: bundleURL, options: [])
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                coordinator.coordinator.coordinate(with: [intent], queue: Self.grantQueue) { error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    let files = DiskBundleFiles(root: intent.url, preferences: preferences)
                    continuation.resume(with: Result { try body(files) })
                }
                // `NSFileCoordinator.h` has `cancel` end "any active file
                // coordination calls", so a cancel taken before this request
                // was made is issued again now.
                if Task.isCancelled { coordinator.coordinator.cancel() }
            }
        } onCancel: {
            coordinator.coordinator.cancel()
        }
    }

    /// Where a granted read's accessor runs.
    private static let grantQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "app.kernova.bundle-read-grants"
        return queue
    }()

    /// One coordinator, shared by the request and the cancel that may end it
    /// on another thread: `NSFileCoordinator.h` states `cancel` "can be called
    /// from any thread".
    private final class PendingCoordination: @unchecked Sendable {
        let coordinator = NSFileCoordinator(filePresenter: nil)
    }

    func writing<T>(
        _ bundleURL: URL, _ key: borrowing VMBundleFileWriteKey,
        _ body: (any VMBundleFileWriting) throws -> T
    ) throws -> T {
        var coordinationError: NSError?
        var result: Result<T, any Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: bundleURL, options: [], error: &coordinationError
        ) { url in
            result = Result { try body(DiskBundleFiles(root: url, preferences: preferences)) }
        }
        return try Self.outcome(result, coordinationError)
    }

    /// The accessor's result, or the error that kept the accessor from running.
    private static func outcome<T>(_ result: Result<T, any Error>?, _ coordinationError: NSError?)
        throws -> T
    {
        if let result { return try result.get() }
        throw coordinationError ?? CocoaError(.fileReadUnknown)
    }
}

/// One bundle's files on disk, as handed to a coordinated accessor.
private struct DiskBundleFiles: VMBundleFileWriting {
    let root: URL
    let preferences: AppPreferences

    func data(atRelativePath relativePath: String) throws -> Data? {
        do {
            return try Data(contentsOf: root.appendingPathComponent(relativePath))
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError
        {
            return nil
        }
    }

    /// Creates the directory the file sits in when it is inside the bundle and
    /// missing — never the bundle itself, so a write to a bundle that is not
    /// there fails rather than inventing one.
    func replace(atRelativePath relativePath: String, with data: Data) throws {
        let url = root.appendingPathComponent(relativePath)
        let parent = url.deletingLastPathComponent()
        if parent.standardizedFileURL != root.standardizedFileURL,
            !FileManager.default.fileExists(atPath: parent.path(percentEncoded: false))
        {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        }
        try data.write(to: url, options: .atomic)
    }

    func localHostState() -> VMLocalHostState {
        guard let kept = keptAs else { return VMLocalHostState() }
        return preferences.localHostState(ofVM: kept.id, inDirectory: kept.fileNumber)
    }

    /// Keeps nothing for a directory ``keptAs`` cannot name, so the read that
    /// follows a write answers a new VM's.
    func setLocalHostState(_ state: VMLocalHostState) {
        guard let kept = keptAs else { return }
        preferences.setLocalHostState(state, ofVM: kept.id, inDirectory: kept.fileNumber)
    }

    /// What this Mac keeps the bundle's local host state under: the VM its
    /// `config.json` identifies, in the directory it is. `nil` where the
    /// volume numbers no directory or no identifier reads.
    ///
    /// Both, so neither a copy of the bundle nor another VM's files put in
    /// this directory answers to what was kept for this one.
    private var keptAs: (id: UUID, fileNumber: UInt64)? {
        struct Identified: Decodable {
            let id: UUID
        }
        guard let fileNumber = CoordinatedBundleFileAccess.fileNumber(ofDirectoryAt: root),
            let configuration = try? data(atRelativePath: VMBundleLayout.configRelativePath),
            let id = try? JSONDecoder().decode(Identified.self, from: configuration).id
        else { return nil }
        return (id, fileNumber)
    }
}
