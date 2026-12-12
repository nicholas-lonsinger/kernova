#if canImport(Darwin) || os(Linux)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import KernovaFileTree
import KernovaLogging
import KernovaSynchronization

/// What the reclaim of exited processes' staging roots goes through when something outside the staging names what is
/// in them: a pasteboard item never outlives the file it names, so every one whose file lands there is withdrawn; a
/// filesystem mounted in a root is unmounted before the root goes.
public protocol AbandonedStagingRetirement: Sendable {
    /// Exited processes' staging roots at `roots` are going: ends whatever outside the staging names them, then runs
    /// `remove`, both off the caller's stack. Called from any thread.
    func retireAbandoned(_ roots: [URL], then remove: @escaping @Sendable () -> Void)
}

/// A retirement for staging whose files something outside it still names when this process ends, so the process
/// leaves its root to the next launch's reclaim rather than removing it.
public protocol StagedContentRetirement: AbandonedStagingRetirement {
    /// This process is ending, leaving its staging at `root` for the next launch to reclaim: withdraws now every
    /// pasteboard item it wrote whose file lands there.
    @MainActor func processEnding(_ root: URL)
}

/// One process's own directory under a staging parent that several processes
/// share, locked for as long as the process holds this object.
///
/// The lock is an ``ExclusiveFileLock`` on the root directory itself, so a root
/// and its lock are one inode: nothing under the parent is live without its
/// lock held, and ``reclaimAbandonedRoots()`` tells a live root from an
/// abandoned one by the lock alone, from any process, whenever it runs. A root
/// appears under its scanned name only once its lock is held: ``claim()`` builds
/// it under a hidden name and renames it into place, and reclaim never judges a
/// hidden entry.
public final class ProcessStagingRoot: Sendable {
    private static let logger = KernovaLogger(
        subsystem: "app.kernova", category: "ProcessStagingRoot")

    /// This root's directory, a fresh name under the parent, kept for the life
    /// of this object. Nothing exists there until ``claim()``.
    public let url: URL

    private let parent: URL

    /// Held across ``claim()``'s file-system work, which it serializes.
    private let directoryLock = Locked<ExclusiveFileLock?>(nil)

    /// What every removal under the parent goes through; nil where nothing outside the staging names a file in it.
    private let retirement: (any StagedContentRetirement)?

    /// A root under `parent` whose removals go through `retirement`; touches no disk.
    public init(parent: URL, retirement: (any StagedContentRetirement)? = nil) {
        self.parent = parent
        self.retirement = retirement
        url = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    /// This process is ending: every pasteboard item it wrote whose file lands under ``url`` is withdrawn now, and
    /// the root is left for the next launch's ``reclaimAbandonedRoots(then:)``.
    @MainActor public func processEnding() {
        retirement?.processEnding(url)
    }

    /// Nothing outside the staging names a file in it: ``url`` and everything under it go now. A root a process leaves
    /// any other way is the next launch's ``reclaimAbandonedRoots(then:)``'s to remove.
    public func remove() {
        assert(retirement == nil, "a root whose files something outside it names goes through processEnding()")
        Self.discard(url)
    }

    /// Removes `url` outright, whatever its depth or modes. Nothing is left to notice the failure but the log:
    /// every caller is already giving the content up.
    package static func discard(_ url: URL) {
        do {
            try StagedItemRemoval.remove(at: url)
        } catch let error as POSIXError where error.code == .ENOENT {
            // Already gone.
        } catch {
            logger.log(
                .error, "Could not remove staged content: \(String(describing: error), privacy: .public)")
        }
    }

    /// Makes sure ``url`` is a directory this object holds the lock on: builds
    /// and locks it the first time, and again under the same name whenever the
    /// directory it locked is no longer the entry at ``url`` — the lock is
    /// advisory, so whatever removes old files there can remove it.
    ///
    /// Call before creating anything under ``url``. A rebuilt root is empty. On Darwin the parent, and with it
    /// everything staged under it, is excluded from backups (``excludeFromBackups(_:)``).
    ///
    /// - Throws: the error that stopped the root being built, `EEXIST` when
    ///   something else occupies ``url``; nothing is left under the parent,
    ///   and a later call tries again.
    public func claim() throws {
        try directoryLock.withLock { directoryLock in
            if let held = directoryLock {
                if Self.isEntry(at: url, lockedBy: held) { return }
                directoryLock = nil
            }

            let manager = FileManager.default
            try manager.createDirectory(at: parent, withIntermediateDirectories: true)
            #if canImport(Darwin)
            Self.excludeFromBackups(parent)
            #endif
            let building = parent.appendingPathComponent(
                "." + url.lastPathComponent, isDirectory: true)
            try manager.createDirectory(at: building, withIntermediateDirectories: false)
            do {
                guard let acquired = try ExclusiveFileLock.tryAcquire(at: building) else {
                    throw POSIXError(.EWOULDBLOCK)
                }
                // The lock rides the inode through the rename.
                do throws(TreeFileSystemError) {
                    try POSIXTreeFileSystem().rename(
                        Array(building.path.utf8), in: treeRootDirectory, to: Array(url.path.utf8),
                        in: treeRootDirectory)
                } catch {
                    throw POSIXError(errno: error.code)
                }
                directoryLock = acquired
            } catch {
                try? StagedItemRemoval.remove(at: building)
                throw error
            }
        }
    }

    /// Claims the root, then creates the directory at `target` under ``url``
    /// and any missing directories between them. ``url`` itself is made only by
    /// ``claim()``, so it never exists without its lock.
    ///
    /// - Throws: the error that stopped the root or a directory being made.
    public func createDirectory(at target: URL) throws {
        try claim()
        let rootPath = url.path
        let targetPath = target.path
        guard targetPath.hasPrefix(rootPath + "/") else {
            preconditionFailure("\(targetPath) is not under the staging root \(rootPath)")
        }
        var current = url
        for component in targetPath.dropFirst(rootPath.count + 1).split(separator: "/") {
            current.appendPathComponent(String(component), isDirectory: true)
            if mkdir(current.path, 0o777) != 0, errno != EEXIST {
                throw POSIXError(errno: errno)
            }
        }
    }

    #if canImport(Darwin)
    /// Marks `directory` excluded from backups, which excludes everything under it: what is staged is the user's
    /// copied content, and neither the sandboxed app's temporary directory (its container's `Data/tmp`) nor the
    /// guest agent's is excluded from Time Machine by any rule Apple documents. `isExcludedFromBackup`: "whether
    /// the resource is excluded from all backups of app data"
    /// ([URLResourceValues.isExcludedFromBackup](https://developer.apple.com/documentation/foundation/urlresourcevalues/isexcludedfrombackup)).
    private static func excludeFromBackups(_ directory: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var directory = directory
        do {
            try directory.setResourceValues(values)
        } catch {
            logger.log(
                .error,
                "Could not exclude the staging directory from backups: \(String(describing: error), privacy: .public)")
        }
    }
    #endif

    /// Whether the entry at `url` is the directory `held` has open.
    private static func isEntry(at url: URL, lockedBy held: ExclusiveFileLock) -> Bool {
        var entry = stat()
        var locked = stat()
        guard stat(url.path, &entry) == 0, fstat(held.descriptor, &locked) == 0 else { return false }
        return entry.st_dev == locked.st_dev && entry.st_ino == locked.st_ino
    }

    /// ``reclaimAbandonedRoots(under:retiring:then:)`` of this root's parent, through its retirement.
    public func reclaimAbandonedRoots(then done: @escaping @Sendable () -> Void = {}) {
        Self.reclaimAbandonedRoots(under: parent, retiring: retirement, then: done)
    }

    /// Removes every visible entry under `parent` whose lock no process holds — an exited process's root, and
    /// anything else left there — once `retirement` has ended what outside the staging names one
    /// (``AbandonedStagingRetirement/retireAbandoned(_:then:)``), then runs `done`.
    ///
    /// A root some process holds is kept, this process's own included; a hidden entry is a root still being built
    /// and is never judged. Each entry taken stays locked until it is gone, so no other reclaimer takes it too.
    /// Safe to run from any process at any time, before or after a root's ``claim()``.
    public static func reclaimAbandonedRoots(
        under parent: URL, retiring retirement: (any AbandonedStagingRetirement)?,
        then done: @escaping @Sendable () -> Void = {}
    ) {
        var abandoned: [(entry: URL, lock: ExclusiveFileLock)] = []
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        for name in names where !name.hasPrefix(".") {
            let entry = parent.appendingPathComponent(name)
            do throws(POSIXError) {
                guard let lock = try ExclusiveFileLock.tryAcquire(at: entry) else { continue }
                abandoned.append((entry, lock))
            } catch let error where error.code == .ENOENT {
                // Another reclaimer removed it first.
            } catch {
                logger.log(
                    .warning,
                    "Could not reclaim staging entry '\(name, privacy: .public)': \(String(describing: error), privacy: .public)"
                )
            }
        }
        let taken = abandoned
        let removeAll: @Sendable () -> Void = {
            for (entry, lock) in taken {
                withExtendedLifetime(lock) { discard(entry) }
            }
            done()
        }
        guard let retirement, !taken.isEmpty else { return removeAll() }
        retirement.retireAbandoned(taken.map(\.entry), then: removeAll)
    }
}
#endif
