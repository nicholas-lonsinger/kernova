import Foundation
import KernovaSynchronization

/// The grants of sandbox access to files and folders this process starts and takes, counted by path: a
/// security-scoped URL's started access, and the grant a pasteboard read took (``PasteboardFileAccess``). Each is a
/// ``Grant``, which gives itself back once.
///
/// Giving a grant back takes away one of the process's grants of that exact path, whichever holder took it, and a
/// pasteboard read past an exhausted grant budget takes none while still naming the file
/// (docs/research/2026-11-18-pasteboard-file-grants.md). So a started access gives its grant back as it ends — its
/// start answered that it took one — while a pasteboard read's is given back only once nothing else here holds the
/// path: a grant the read never took then costs no other holder its access.
///
/// A grant is counted under its path with its links resolved, which reaches the file system, so the count is made on
/// the platform's ``Platform/settle`` and never on the thread that took the grant, which may be the main thread: a
/// volume that does not answer holds up only the count. No pasteboard read's grant is given back while any grant is
/// still to be counted, since it may be one of the same path.
public final class SandboxFileGrants: Sendable {
    /// This process's grants.
    public static let shared = SandboxFileGrants(.system)

    /// The calls into the sandbox the grants make, and where they count a grant.
    public struct Platform: Sendable {
        /// Starts access to a security-scoped URL, true when it took a grant.
        public var start: @Sendable (URL) -> Bool
        /// Gives back one grant of the URL's path.
        public var stop: @Sendable (URL) -> Void
        /// Runs a count of a grant, which reaches the file system, off the thread that took it.
        public var settle: @Sendable (@escaping @Sendable () -> Void) -> Void

        /// Calls that make `start` and `stop`, counting each grant on `settle`.
        public init(
            start: @escaping @Sendable (URL) -> Bool, stop: @escaping @Sendable (URL) -> Void,
            settle: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = Platform.counting
        ) {
            self.start = start
            self.stop = stop
            self.settle = settle
        }

        /// Counts each grant on a serial queue of its own.
        public static let counting: @Sendable (@escaping @Sendable () -> Void) -> Void = { count in
            countingQueue.async(execute: count)
        }

        private static let countingQueue = DispatchQueue(label: "app.kernova.sandbox-file-grants", qos: .utility)

        /// The App Sandbox's.
        public static let system = Platform(
            start: { $0.startAccessingSecurityScopedResource() }, stop: { $0.stopAccessingSecurityScopedResource() })
    }

    /// Where a grant stands in its count.
    fileprivate enum Count: Sendable {
        /// Not counted yet; given back as soon as it is, when `released`.
        case unsettled(released: Bool)
        /// Counted under this path.
        case counted(String)
        /// Given back.
        case released
    }

    /// One grant this process holds of `url`'s path, given back once: at ``release()``, or once nothing holds it.
    public final class Grant: Sendable {
        /// The URL the grant was taken through.
        public let url: URL
        fileprivate let started: Bool
        private let grants: SandboxFileGrants
        /// Guarded by `grants`' lock: read and written only while it is held.
        fileprivate let count = Locked(Count.unsettled(released: false))

        fileprivate init(url: URL, grants: SandboxFileGrants, started: Bool) {
            self.url = url
            self.grants = grants
            self.started = started
        }

        /// Gives the grant back, the first time only.
        public func release() {
            grants.release(self)
        }

        deinit {
            release()
        }
    }

    /// One path's holders.
    private struct Holders {
        var count = 0
        /// The pasteboard reads' grants of the path whose holders let them go, given back once no holder remains.
        var released: [URL] = []
    }

    private struct State {
        var paths: [String: Holders] = [:]
        /// How many grants are taken and not yet counted.
        var unsettled = 0
        /// The paths whose last holder let go while a grant was still to be counted.
        var unheld: Set<String> = []
    }

    private let platform: Platform
    private let state = Locked(State())

    /// Grants that `platform` takes and gives back.
    public init(_ platform: Platform) {
        self.platform = platform
    }

    /// Starts access to the security-scoped `url`: the grant it took, or nil when it took none.
    public func startAccessing(_ url: URL) -> Grant? {
        let started = state.withLock { state in
            guard platform.start(url) else { return false }
            state.unsettled += 1
            return true
        }
        guard started else { return nil }
        return settling(Grant(url: url, grants: self, started: true))
    }

    /// The grant a pasteboard read took of the file or folder `url` names.
    package func pasteboardGranted(_ url: URL) -> Grant {
        state.withLock { $0.unsettled += 1 }
        return settling(Grant(url: url, grants: self, started: false))
    }

    /// `grant`, its count made on the platform's ``Platform/settle``.
    private func settling(_ grant: Grant) -> Grant {
        let url = grant.url
        // Held until counted, so a grant let go first is given back once it is.
        platform.settle {
            let path = Self.path(of: url)
            self.state.withLock { state in
                state.unsettled -= 1
                let released = grant.count.withLock { count -> Bool in
                    defer { count = .counted(path) }
                    if case .unsettled(released: true) = count { return true }
                    return false
                }
                state.paths[path, default: Holders()].count += 1
                if released { self.letGo(grant, in: &state) }
                if state.unsettled == 0 { self.giveBackUnheld(in: &state) }
            }
        }
        return grant
    }

    /// `grant` is let go: given back now when counted, and once counted when not.
    private func release(_ grant: Grant) {
        state.withLock { state in
            let counted = grant.count.withLock { count -> Bool in
                switch count {
                case .unsettled: count = .unsettled(released: true)
                case .counted: return true
                case .released: break
                }
                return false
            }
            if counted { letGo(grant, in: &state) }
        }
    }

    /// A counted grant is let go: a started access's is given back now, a pasteboard read's once its path has no
    /// holder and no grant is still to be counted, and the last holder gives back every pasteboard read's grant of
    /// the path.
    private func letGo(_ grant: Grant, in state: inout State) {
        guard case .counted(let path) = grant.count.withLock({ $0 }) else { return }
        grant.count.withLock { $0 = .released }
        guard var holders = state.paths[path] else { return }
        if grant.started { platform.stop(grant.url) } else { holders.released.append(grant.url) }
        holders.count -= 1
        state.paths[path] = holders
        guard holders.count <= 0 else { return }
        state.unheld.insert(path)
        if state.unsettled == 0 { giveBackUnheld(in: &state) }
    }

    /// Gives back every pasteboard read's grant of each path whose last holder let go and that no grant counted since
    /// holds.
    private func giveBackUnheld(in state: inout State) {
        for path in state.unheld {
            guard let holders = state.paths[path], holders.count <= 0 else { continue }
            state.paths[path] = nil
            for url in holders.released { platform.stop(url) }
        }
        state.unheld = []
    }

    /// `url`'s path as it stands, its links resolved, so a started access's URL and a pasteboard's name one path alike.
    private static func path(of url: URL) -> String {
        url.resolvingSymlinksInPath().path
    }
}
