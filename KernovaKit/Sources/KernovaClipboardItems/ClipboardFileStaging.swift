#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaStaging
import KernovaSynchronization

/// The local directories the far side's file representations land in, so a
/// platform clipboard can publish each as a reference to a file this side
/// holds (``ClipboardPublication/Flavor/file(representation:)``).
///
/// One directory per offer generation; the newest ``maxGenerations`` are kept,
/// so a file a newer offer's publication replaced survives while a paste of it
/// still copies it out, and the generation past them deletes the oldest,
/// retracting nothing from the clipboard. An eviction deletes no file a
/// publication of this side names, or an offer can still serve: a far-side
/// offer's pulls land in its own generation only while this side's publication
/// of it stands, and every later offer's publication replaces what an earlier
/// one left, a pasted file kept included; this side's own offer calls in what
/// its clipboard holds only as a promise to a generation of its own, which only
/// the far side's pulls of that offer read, and only while it is this side's
/// one open offer.
///
/// Each instance owns a private root (the label plus a per-instance component)
/// under its process's ``ProcessStagingRoot``. What it keeps stays for as long
/// as the process runs, and goes with the whole process root at the next
/// launch's ``ProcessStagingRoot/reclaimAbandonedRoots()``.
public final class ClipboardFileStaging: Sendable {
    /// Number of recent generation directories kept alive.
    public static let maxGenerations = 3

    /// The process root everything this staging makes is under.
    public let stagingRoot: ProcessStagingRoot
    private let root: URL

    /// The lock also serializes every filesystem change under ``root``, so the
    /// I/O each method does stays inside its `withLock`.
    private struct State: Sendable {
        /// Generation directories in arrival order (oldest first).
        var generationDirs: [GenerationDir] = []

        /// Returns the directory for `generation` under `root`, creating it on
        /// first use and evicting the oldest past ``maxGenerations``.
        ///
        /// - Throws: a filesystem error if the directory can't be created.
        mutating func directory(for generation: UInt64, root: URL, stagingRoot: ProcessStagingRoot) throws -> URL {
            if let existing = generationDirs.first(where: { $0.generation == generation }) {
                return existing.dir
            }
            let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try stagingRoot.createDirectory(at: dir)
            generationDirs.append(GenerationDir(generation: generation, dir: dir))
            while generationDirs.count > ClipboardFileStaging.maxGenerations {
                ProcessStagingRoot.discard(generationDirs.removeFirst().dir)
            }
            return dir
        }
    }

    private struct GenerationDir: Sendable {
        let generation: UInt64
        let dir: URL
    }

    private let state = Locked(State())

    /// Staging that keeps the newest ``maxGenerations`` generations.
    ///
    /// - Parameters:
    ///   - label: distinguishes co-resident roots (e.g. `"agent"` vs `"host"`).
    ///     The root nests a unique per-instance component under the label, so two
    ///     same-label instances never share a root.
    ///   - root: the process root the label nests under — the process's own in
    ///     production.
    public init(label: String, root: ProcessStagingRoot) {
        stagingRoot = root
        self.root =
            root.url
            .appendingPathComponent(label, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    /// Reserves a fresh empty directory under the generation directory for a
    /// caller that materializes files it does not name — a window drop whose
    /// promised files arrive with the source app's own names.
    ///
    /// - Throws: a filesystem error if the directory can't be created.
    public func reserveScratchDirectory(generation: UInt64) throws -> URL {
        try state.withLock { state in
            let directory = try state.directory(for: generation, root: root, stagingRoot: stagingRoot)
            let url = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try stagingRoot.createDirectory(at: url)
            return url
        }
    }
}
#endif
