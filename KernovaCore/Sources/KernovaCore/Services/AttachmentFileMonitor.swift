import Foundation
import KernovaLogging

/// Reactive existence tracker for the user-supplied file paths a VM points at
/// (external storage disks, removable media, shared directories).
///
/// Each tracked path that exists holds one ``FileWatch`` on the item itself,
/// opened inside its bookmark's scope. Any event on it re-probes the path, and
/// the re-probe opens the watch afresh on whatever the path now holds: the
/// file moved, replaced or gone. A path whose item is gone holds no watch, so
/// a file's return to its path, like a path missing when tracking starts, is
/// picked up by the triggers that reach ``revalidate()`` — app activation and
/// volume mount/unmount from here, plus the settings shell's call when its
/// pane comes back. The authoritative check runs at VM start; this only backs
/// a warning affordance.
@MainActor
@Observable
package final class AttachmentFileMonitor {
    nonisolated fileprivate static let logger = KernovaLogger(
        subsystem: "app.kernova", category: "AttachmentFileMonitor")

    /// Latest known existence flag for each watched path.
    package private(set) var existsByPath: [String: Bool] = [:]

    /// The live watch on each tracked path whose item the last probe opened.
    ///
    /// One entry per path, so a re-probe's watch replaces the one it came from,
    /// and a path dropped from tracking drops its watch with it.
    @ObservationIgnored
    private var watchByPath: [String: FileWatch] = [:]

    /// The re-probe triggers' registrations, removed when the monitor goes.
    @ObservationIgnored
    private var triggerObservations: [HostNotification.Observation] = []

    /// Most recent path set requested via `setPaths(_:)`.
    ///
    /// Recorded synchronously at the start of each call, so work whose path the
    /// caller has since un-requested can be dropped after an `await`.
    @ObservationIgnored
    private var desiredPaths: Set<String> = []

    /// Security bookmark for each tracked path that has one, so each probe can
    /// run under a momentary scope.
    @ObservationIgnored
    private var bookmarkByPath: [String: Data] = [:]

    /// Paths waiting for a probe, taken by the one drain that is running.
    @ObservationIgnored
    private var pendingProbes: Set<String> = []

    /// The drain working through ``pendingProbes``; `nil` while none is.
    ///
    /// Probes run one batch at a time, so the answer a later probe applies is
    /// never overwritten by an earlier one's, and a burst of events or triggers
    /// folds into the batch after the one in flight.
    @ObservationIgnored
    private var drainTask: Task<Void, Never>?

    /// Re-probes on `hostNotifications`' volume mounts and unmounts and app
    /// activation.
    package init(hostNotifications: HostNotifications) {
        triggerObservations = [
            hostNotifications.volumeDidMount, hostNotifications.volumeDidUnmount,
            hostNotifications.appDidBecomeActive,
        ].map { trigger in
            trigger.observe { [weak self] in self?.revalidate() }
        }
    }

    /// Latest known existence flag for `path`.
    ///
    /// Optimistically `true` for paths not yet determined, so the UI does not
    /// flash a missing-file indicator while the first probe settles.
    package func exists(_ path: String) -> Bool {
        existsByPath[path] ?? true
    }

    /// Replaces the set of paths being watched, keyed path → security bookmark
    /// (`nil` for paths without one).
    ///
    /// Idempotent: only diff churn triggers FS work, and the blocking syscalls run
    /// on a detached utility-priority Task so a stale network mount cannot freeze
    /// the UI. Concurrent calls coalesce — the last call wins for *desired state*,
    /// and a probe result for a path since un-desired is discarded.
    package func setPaths(_ refs: [String: Data?]) async {
        let next = Set(refs.keys.filter { !$0.isEmpty })
        desiredPaths = next
        bookmarkByPath = refs.reduce(into: [:]) { partial, entry in
            if !entry.key.isEmpty, let bookmark = entry.value {
                partial[entry.key] = bookmark
            }
        }

        // Drop entries no longer wanted. All in-memory, runs immediately.
        for path in Set(existsByPath.keys).subtracting(next) {
            detach(path: path)
        }

        let added = next.subtracting(Set(existsByPath.keys))
        guard !added.isEmpty else { return }
        await reprobe(added)
    }

    /// Re-probes every tracked path.
    ///
    /// The re-probe entry point for what the per-path watches cannot see:
    /// `setPaths(_:)` only diffs, so a path it already answered for keeps that
    /// answer until a watch event or this runs. Fired here on app activation and
    /// on volume mount/unmount, and called by the settings shell when its pane
    /// comes back.
    ///
    /// Returns as soon as the sweep is scheduled.
    package func revalidate() {
        let paths = desiredPaths
        Task { [weak self] in await self?.reprobe(paths) }
    }

    /// Tear-down for a single path.
    private func detach(path: String) {
        existsByPath.removeValue(forKey: path)
        bookmarkByPath.removeValue(forKey: path)
        watchByPath.removeValue(forKey: path)
        pendingProbes.remove(path)
    }

    /// Probes `paths` and returns once they have been, whichever drain did it.
    private func reprobe(_ paths: Set<String>) async {
        pendingProbes.formUnion(paths)
        if drainTask == nil {
            drainTask = Task { await drainProbes() }
        }
        await drainTask?.value
    }

    private func drainProbes() async {
        while !pendingProbes.isEmpty {
            let batch = pendingProbes.intersection(desiredPaths)
            pendingProbes = []
            guard !batch.isEmpty else { continue }

            let probed = await Self.probeOffMain(
                batch, bookmarks: bookmarkByPath,
                changed: { [weak self] path in
                    Task { @MainActor in await self?.reprobe([path]) }
                })

            // Filtered through the *current* desire, so a path un-requested
            // during the await is dropped, its watch with it.
            for (path, result) in probed where desiredPaths.contains(path) {
                watchByPath[path] = result.watch
                guard existsByPath[path] != result.exists else { continue }
                if existsByPath[path] != nil {
                    Self.logger.log(
                        .notice,
                        "Attachment existence changed: \(path, privacy: .public) -> \(result.exists, privacy: .public)"
                    )
                }
                existsByPath[path] = result.exists
            }
        }
        drainTask = nil
    }

    /// What one path's probe found: whether the item exists, and the watch
    /// opened on it, if one could be.
    private struct Probed: Sendable {
        let exists: Bool
        let watch: FileWatch?
    }

    /// Probes each of `paths` on a detached utility-priority task, so a stale
    /// network mount cannot freeze the main actor. `changed` is called with a
    /// path whose watch fires.
    ///
    /// The watch is armed before existence is read, so a deletion after the read
    /// reaches the watch, and one before it reaches the read.
    nonisolated private static func probeOffMain(
        _ paths: Set<String>, bookmarks: [String: Data], changed: @escaping @Sendable (String) -> Void
    ) async -> [String: Probed] {
        await Task.detached(priority: .utility) {
            Dictionary(
                uniqueKeysWithValues: paths.map { path in
                    let watch = FileWatch(path: path, bookmark: bookmarks[path]) { changed(path) }
                    let exists = SecurityScopedBookmark.fileExists(atPath: path, bookmark: bookmarks[path])
                    return (path, Probed(exists: exists, watch: watch))
                })
        }.value
    }
}

/// A watch on one file or directory that calls its handler when the item is
/// deleted, renamed or revoked — never on a write, which a running VM makes
/// to its disk image continuously, or on an entry change in a directory.
///
/// Owns the `O_EVTONLY` descriptor it opens: the source's cancel handler,
/// which runs exactly once, closes it, and the watch cancels the source when
/// its last reference goes. The bookmark's scope is held only across the open;
/// the descriptor keeps delivering after it ends.
private final class FileWatch: Sendable {
    private let source: any DispatchSourceFileSystemObject

    /// Watches what `bookmark` resolves to, or `path` without one; `nil`
    /// (logged) when the item cannot be opened — absent, or refused by the
    /// sandbox.
    init?(path: String, bookmark: Data?, changed: @escaping @Sendable () -> Void) {
        var openErrno: Int32 = 0
        let descriptor = SecurityScopedBookmark.withResolvedURL(
            bookmark: bookmark, fallback: URL(fileURLWithPath: path),
            options: SecurityScopedBookmark.advisoryResolution
        ) { url in
            let descriptor = open(url.path(percentEncoded: false), O_EVTONLY | O_CLOEXEC)
            openErrno = errno
            return descriptor
        }
        guard descriptor >= 0 else {
            AttachmentFileMonitor.logger.log(
                .debug,
                "Could not open for monitoring (errno=\(openErrno, privacy: .public)): \(path, privacy: .public)"
            )
            return nil
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.delete, .rename, .revoke],
            queue: .global(qos: .utility))
        source.setEventHandler(handler: changed)
        source.setCancelHandler { close(descriptor) }
        source.resume()
        self.source = source
    }

    deinit {
        source.cancel()
    }
}
