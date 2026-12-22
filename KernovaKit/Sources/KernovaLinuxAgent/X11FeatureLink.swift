#if os(Linux)
// Apple's Dispatch marks `DispatchQueue` `Sendable`; swift-corelibs-libdispatch does not.
@preconcurrency import Dispatch
import KernovaAgentCore
import KernovaLogging
import KernovaSynchronization
import KernovaX11Clipboard

/// A GNOME desktop's X11 display and that display's authority file.
struct X11Display: Sendable {
    /// A `DISPLAY` value.
    let name: String
    /// The `XAUTHORITY` path.
    let authority: String
}

/// What a session peer's feature builds over an X11 connection of its own, made once, when the feature first becomes
/// usable on the connection to the host — on a Wayland desktop that starts its X server, Xwayland, where it is not
/// running — and kept for the life of the process. A connect that fails is final.
///
/// Every input runs on one serial queue in the order the runtime delivered it, so what arrives while the connect runs
/// waits behind it, and reaches what the connect built.
final class X11FeatureLink<Built: Sendable>: Sendable {
    /// How long the connect waits for the display's answers.
    static var deadline: CoreDuration { .seconds(10) }

    private enum State: Sendable {
        /// The feature has not been usable: the one connect, not yet run.
        case unopened(@Sendable () -> Result<X11Connection, X11ConnectFailure>)
        case built(Built)
        /// The connect failed.
        case failed
    }

    private let display: String
    /// What the records call the feature.
    private let name: String
    private let logger: KernovaLogger
    private let queue: DispatchQueue
    private let inbox = MainActorInbox()
    private let state: Locked<State>

    /// A connection to `display` for the feature the records call `name`, its inputs on a queue labelled `label`.
    init(display: X11Display, name: String, label: String, logger: KernovaLogger) {
        self.display = display.name
        self.name = name
        self.logger = logger
        queue = DispatchQueue(label: label)
        state = Locked(
            .unopened {
                do throws(X11ConnectFailure) {
                    return .success(
                        try X11Connection(
                            display: display.name, authority: display.authority, deadline: Self.deadline))
                } catch {
                    return .failure(error)
                }
            })
    }

    /// Runs `body` on the queue once every earlier input is done.
    func input(_ body: @escaping @Sendable () -> Void) {
        queue.async(execute: body)
    }

    /// What the connect built, once it has; from any thread.
    var built: Built? {
        if case .built(let built) = state.withLock({ $0 }) { built } else { nil }
    }

    /// Hands `body` what was built, for an event that follows the feature's first usable; from an input.
    func event(_ body: (Built) -> Void) {
        switch state.withLock({ $0 }) {
        case .built(let built): body(built)
        case .unopened: assertionFailure("an event of \(name) before it was usable")
        // Sent before the host read the absence, which ended its stream.
        case .failed: break
        }
    }

    /// The feature is usable or not; from an input. What is built hears it through `changed`. The first usable
    /// otherwise connects: `absent` hears why that failed, and `connected` returns, for the main actor, the build over
    /// the connection and then what starts it, which the queue runs before any later input.
    func usable(
        _ usable: Bool, changed: (Built) -> Void, absent: (String) -> Void,
        connected: (X11Connection) -> @MainActor @Sendable () -> (Built, start: @MainActor () -> Void)
    ) {
        switch state.withLock({ $0 }) {
        case .built(let built): changed(built)
        case .unopened(let open) where usable:
            logger.log(
                .notice, "\(name, privacy: .public) is on: connecting to X11 display \(display, privacy: .public)")
            let started = DispatchTime.now()
            switch open() {
            case .failure(let failure):
                state.withLock { $0 = .failed }
                let reason = String(describing: failure)
                logger.log(
                    .notice,
                    "\(name, privacy: .public) is unavailable: connecting to X11 display \(display, privacy: .public) failed: \(reason, privacy: .public)"
                )
                absent("the X11 connection failed: \(reason)")
            case .success(let connection):
                let milliseconds = (DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
                logger.log(
                    .notice,
                    "Connected to X11 display \(display, privacy: .public) in \(milliseconds, privacy: .public) ms")
                let build = connected(connection)
                // The build runs on the main actor, which never waits on this queue; until it has run, no later input
                // does.
                queue.suspend()
                inbox.send { [self] in
                    let (built, start) = build()
                    state.withLock { $0 = .built(built) }
                    start()
                    queue.resume()
                }
            }
        case .unopened, .failed: break
        }
    }

    /// For a process ending: once every input before it is done, closes what was built through `close`, which calls
    /// the completion it is handed once; `completion` at once with nothing built.
    func close(
        _ close: @escaping @Sendable (Built, @escaping @Sendable () -> Void) -> Void,
        then completion: @escaping @Sendable () -> Void
    ) {
        queue.async { [self] in
            guard let built else { return completion() }
            close(built, completion)
        }
    }
}
#endif
