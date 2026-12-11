import Foundation
import KernovaKit
import KernovaSynchronization

/// The App Sandbox's grants of access to paths, counted as a Mac counts them: one count per exact path, which every
/// grant taken — a pasteboard read's, a security-scoped start's — raises and every grant given back lowers, whichever
/// holder took it (docs/research/2026-11-18-pasteboard-file-grants.md).
///
/// A give-back of a path holding no grant changes nothing, as on a Mac, and is recorded: it gave back more grants of
/// the path than were taken, so had another holder held the path, it would have taken that holder's grant.
public final class FakeSandbox: Sendable {
    private struct State: Sendable {
        var counts: [String: Int] = [:]
        var unheldGiveBacks: [String] = []
        /// The pasteboard generation `readItems` were read in.
        var readGeneration = 0
        /// The items whose file URL was read in `readGeneration`.
        var readItems: Set<Int> = []
        /// The counts of grants ``SandboxFileGrants`` has yet to make, under ``Settling/whenTold``.
        var settles: [@Sendable () -> Void] = []
    }

    /// When ``fileGrants`` counts each grant it holds.
    public enum Settling: Sendable {
        /// As the grant is taken, on the thread taking it.
        case immediately
        /// Only at ``settle()``, every grant still to be counted.
        case whenTold
    }

    private let state: Locked<State>

    /// Fires after every grant and give-back; await it instead of polling.
    public let changed: AsyncGate

    /// The process's grants as ``SandboxFileGrants`` holds them over this sandbox: a start takes a grant and
    /// answers that it did.
    public let fileGrants: SandboxFileGrants

    /// A sandbox granting nothing yet, whose grants ``fileGrants`` counts as `settling` says.
    public init(settling: Settling = .immediately) {
        let state = Locked(State())
        let changed = AsyncGate()
        self.state = state
        self.changed = changed
        fileGrants = SandboxFileGrants(
            SandboxFileGrants.Platform(
                start: { url in
                    Self.take(url, in: state, changed)
                    return true
                },
                stop: { url in
                    state.withLock { state in
                        let path = Self.path(of: url)
                        guard let count = state.counts[path], count > 0 else {
                            return state.unheldGiveBacks.append(path)
                        }
                        state.counts[path] = count - 1
                    }
                    changed.notify()
                },
                settle: { count in
                    switch settling {
                    case .immediately: count()
                    case .whenTold: state.withLock { $0.settles.append(count) }
                    }
                }))
    }

    /// Makes every count of a grant ``fileGrants`` has yet to make, in the order they were taken.
    public func settle() {
        let settles = state.withLock { state in
            defer { state.settles = [] }
            return state.settles
        }
        for count in settles { count() }
    }

    /// A pasteboard read took a grant of `url`'s path.
    public func grant(_ url: URL) {
        Self.take(url, in: state, changed)
    }

    /// A read of the file URL `url` that pasteboard item `index` names, in the generation `changeCount` counts: the
    /// first of the generation takes a grant, as a pasteboard read on a Mac does, and a later one none.
    public func read(fileURL url: URL, ofItem index: Int, at changeCount: Int) {
        let first = state.withLock { state in
            if state.readGeneration != changeCount {
                state.readGeneration = changeCount
                state.readItems = []
            }
            return state.readItems.insert(index).inserted
        }
        if first { grant(url) }
    }

    /// How many grants of `url`'s path the process holds.
    public func grants(of url: URL) -> Int {
        state.withLock { $0.counts[Self.path(of: url)] ?? 0 }
    }

    /// Each path given back while it held no grant, in order.
    public var unheldGiveBacks: [String] { state.withLock { $0.unheldGiveBacks } }

    private static func take(_ url: URL, in state: Locked<State>, _ changed: AsyncGate) {
        state.withLock { $0.counts[path(of: url), default: 0] += 1 }
        changed.notify()
    }

    private static func path(of url: URL) -> String {
        url.resolvingSymlinksInPath().path
    }
}
