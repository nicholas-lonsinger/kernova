#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaStaging

/// The local directories the far side's representations land in, so a platform clipboard can publish each FILE or
/// FOLDER as a reference to one this side holds (``ClipboardPublication/Flavor/file(representation:)``).
///
/// Each landing has a directory of its own, which the offer it belongs to removes (``ClipboardRemoteOffer``): the
/// staging keeps none. Each instance owns a private root (the label plus a per-instance component) under its
/// process's ``ProcessStagingRoot``, so what a process that exited left there goes with the whole process root at the
/// next launch's ``ProcessStagingRoot/reclaimAbandonedRoots(then:)``.
public final class ClipboardFileStaging: Sendable {
    /// The process root everything this staging makes is under.
    let stagingRoot: ProcessStagingRoot
    private let root: URL

    /// Staging under `root`.
    ///
    /// - Parameters:
    ///   - label: distinguishes co-resident roots (e.g. `"agent"` vs `"host"`).
    ///     The root nests a unique per-instance component under the label, so two
    ///     same-label instances never share a root.
    ///   - root: the process root the label nests under — the process's own in
    ///     production.
    init(label: String, root: ProcessStagingRoot) {
        stagingRoot = root
        self.root =
            root.url
            .appendingPathComponent(label, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    /// Reserves a fresh empty directory for one landing, which whoever reserved it removes.
    ///
    /// - Throws: a filesystem error if the directory can't be created.
    func reserveScratchDirectory() throws -> URL {
        let url = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try stagingRoot.createDirectory(at: url)
        return url
    }
}
#endif
