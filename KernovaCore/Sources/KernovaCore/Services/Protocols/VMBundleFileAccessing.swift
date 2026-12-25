import Foundation

/// What holds a bundle's run lock for as long as it is retained, released the
/// moment the last reference goes.
package typealias VMBundleLockHolder = AnyObject & Sendable

/// What keeps a watch on a bundle's locks armed for as long as it is
/// retained, disarmed the moment the last reference goes.
package typealias VMBundleLockReleaseWatch = AnyObject & Sendable

/// Where a VM bundle's state files are read and replaced, one coordinated
/// access at a time, and where its directory's run lock is taken.
///
/// Each call wraps its whole body in one coordination on the bundle directory,
/// so every file the body touches is read or replaced under it. A body must
/// not start a second access on the same bundle: a nested coordination of the
/// same package from the same thread waits on the outer one forever.
package protocol VMBundleFileAccessing: Sendable {
    /// Takes the run lock on the bundle directory at `bundleURL` without
    /// waiting.
    ///
    /// The lock rides the directory's inode, so it holds across a rename, a
    /// Finder move and a move to the Trash; the kernel releases it when the
    /// process exits.
    ///
    /// - Returns: what holds the lock, or `nil` when another holder has it —
    ///   another copy of Kernova, or this process's own earlier acquire.
    /// - Throws: why the directory could not be opened.
    func lockBundle(at bundleURL: URL) throws -> (any VMBundleLockHolder)?

    /// Whether any holder has the run lock on the bundle directory at
    /// `bundleURL`, this process's own included — so asked only while this
    /// copy holds none, when a holder can only be another copy.
    ///
    /// - Throws: why the directory could not be opened.
    func isBundleLockedElsewhere(at bundleURL: URL) throws -> Bool

    /// Arms a watch on the bundle directory at `bundleURL` that calls
    /// `released`, on any thread, each time a holder lets go of a lock on it
    /// — another copy of Kernova's run lock among them. Taking a lock calls
    /// nothing.
    ///
    /// The watch rides the directory's inode, as the run lock does.
    ///
    /// - Throws: why the directory could not be opened.
    func watchBundleLockReleases(
        at bundleURL: URL, _ released: @escaping @Sendable () -> Void
    ) throws -> any VMBundleLockReleaseWatch

    /// When the bundle directory at `bundleURL` was put in the directory
    /// holding it (`URLResourceKey.addedToDirectoryDateKey`), `nil` where its
    /// volume keeps no such date or the directory can't be read.
    ///
    /// Every copy of Kernova reads the one date the file system keeps.
    /// Publishing a staged bundle sets it, and a write inside the bundle
    /// leaves it, so the newer of two bundles is the one added later.
    func dateAdded(ofBundleAt bundleURL: URL) -> Date?

    /// The number of the directory at `bundleURL` on its volume
    /// (``VMBundleIdentity/fileNumber``), `nil` where nothing is there or the
    /// volume reports none.
    func fileNumber(ofBundleAt bundleURL: URL) -> UInt64?

    /// The part of VM `id`'s host state this Mac keeps for the bundle
    /// directory at `bundleURL`, apart from the files in it
    /// (``VMLocalHostState``); a new VM's where none is kept for that VM in
    /// that directory. Asked under a coordinated access to the bundle.
    func localHostState(ofVM id: UUID, inBundleAt bundleURL: URL) -> VMLocalHostState

    /// Keeps `state` as ``localHostState(ofVM:inBundleAt:)`` answers it from
    /// now on, under a coordinated write of the bundle.
    func keepLocalHostState(_ state: VMLocalHostState, ofVM id: UUID, inBundleAt bundleURL: URL) throws

    /// Runs `body` under a coordinated read of the bundle at `bundleURL`.
    func reading<T>(_ bundleURL: URL, _ body: (any VMBundleFileReading) throws -> T) throws -> T

    /// Runs `body` under a coordinated read of the bundle at `bundleURL` once
    /// the read is granted, holding no thread while it waits — however long
    /// another process's write claim on the bundle keeps it waiting.
    ///
    /// Cancelling the calling task while the read waits throws
    /// `CocoaError(.userCancelled)`; once `body` runs, it runs to its end.
    func readingWhenGranted<T: Sendable>(
        _ bundleURL: URL, _ body: @escaping @Sendable (any VMBundleFileReading) throws -> T
    ) async throws -> T

    /// Runs `body` under a coordinated write of the bundle at `bundleURL`.
    func writing<T>(
        _ bundleURL: URL, _ key: borrowing VMBundleFileWriteKey,
        _ body: (any VMBundleFileWriting) throws -> T
    ) throws -> T
}

/// The files of one bundle as a coordinated access sees them.
package protocol VMBundleFileReading {
    /// The bytes at `relativePath` inside the bundle, or `nil` when no file is
    /// there; throws when one is there and cannot be read.
    func data(atRelativePath relativePath: String) throws -> Data?
}

/// ``VMBundleFileReading`` plus the one write a state file takes.
package protocol VMBundleFileWriting: VMBundleFileReading {
    /// Replaces the file at `relativePath` with `data` in one atomic step,
    /// creating the directory it sits in when that is missing inside the
    /// bundle; a bundle that is not there fails the write.
    func replace(atRelativePath relativePath: String, with data: Data) throws
}
