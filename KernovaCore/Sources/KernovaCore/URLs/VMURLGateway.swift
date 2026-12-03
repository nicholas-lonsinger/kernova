import Foundation
import KernovaCommandModel
import KernovaLogging

/// The `kernova:` link front door: everything a clicked link asks of Kernova
/// passes through here and reaches ``VMCommandCore``.
///
/// **Readiness:** a link can be delivered while the app's first library read is
/// still in flight — a cold launch from a link is the ordinary case — and a
/// verb run against a library that has not landed yet refuses with "no virtual
/// machine named…", so every route awaits ``LibraryReadiness`` first.
/// **Addressing:** a
/// link carries text a person wrote, so it addresses VMs by
/// ``VMSelector/idOrName(_:)``.
///
/// It presents its own refusals, unlike ``VMIntentGateway``: a link has nobody
/// to answer to, so the app is the only place its refusal can land — and it
/// summons the library to land it in, because an alert with no window to show
/// in is one the person only meets later, stale, when they next open Kernova.
@MainActor
package final class VMURLGateway {
    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "VMURLGateway")

    private let commands: VMCommandCore
    /// The app's first library read, shared with every other front door.
    private let readiness: LibraryReadiness
    /// Readies the app to put up a surface something outside the process asked
    /// for. It does not activate the app: the opener's Launch Services request
    /// carries the activation (`NSWorkspace.OpenConfiguration.activates`
    /// defaults to `true`).
    private let prepareToSurface: @MainActor @Sendable () -> Void
    /// Puts the library window on screen, which is where an alert is shown.
    private let summonLibrary: @MainActor () -> Void
    /// Shows the user what a link was refused for, and what it asked.
    private let present: @MainActor (CommandError, FailedAction) -> Void

    package init(
        commands: VMCommandCore,
        readiness: LibraryReadiness,
        prepareToSurface: @escaping @MainActor @Sendable () -> Void,
        summonLibrary: @escaping @MainActor () -> Void,
        present: @escaping @MainActor (CommandError, FailedAction) -> Void
    ) {
        self.commands = commands
        self.readiness = readiness
        self.prepareToSurface = prepareToSurface
        self.summonLibrary = summonLibrary
        self.present = present
    }

    /// Answers one `kernova:` link: waits for the first library read, runs the
    /// verb, and shows whatever it refused.
    ///
    /// The verb runs under an ``ActivationRequester`` that only readies the
    /// app, so a verb readies it at the moment it surfaces and a refused one
    /// leaves it as it was.
    ///
    /// Only a route waits for the library read — what a link *says* is decided
    /// by the URL alone, so a link naming no route Kernova offers is refused
    /// straight away.
    package func handle(_ url: URL) async {
        switch VMURLRoute.delivery(of: url) {
        case .notALink:
            Self.logger.log(.fault, "A URL carrying no Kernova link reached the link front door")
            assertionFailure("A URL carrying no Kernova link reached the link front door: \(url)")
        case .refused(let refusal):
            Self.logger.log(.notice, "Refused a Kernova link: \(refusal.message, privacy: .public)")
            surface(.invalidArgument(refusal.message), failing: .openLink)
        case .route(let route):
            Self.logger.log(
                .notice,
                "Kernova link asks \(route.verb.rawValue, privacy: .public) of '\(route.selector.displayText, privacy: .private)'"
            )
            await readiness.ready()
            ActivationRequester.$current.withValue(ActivationRequester(prepareToSurface)) {
                run(route)
            }
        }
    }

    /// Runs the route's verb, surfacing whatever it refused.
    ///
    /// Nothing is summoned when the verb runs: it puts on screen exactly the
    /// surface the link asked for, and a library window behind that is one
    /// nobody asked for.
    private func run(_ route: VMURLRoute) {
        do {
            switch route {
            case .open(let selector): try commands.open(selector)
            case .reveal(let selector): try commands.reveal(selector)
            }
        } catch let refusal as CommandError {
            surface(refusal, failing: action(of: route))
        } catch {
            surface(.failed(verb: route.verb, error: error), failing: action(of: route))
        }
    }

    /// What `route` was asking, naming its VM by the name the library knows
    /// it by, or by what the link said where no VM answers.
    private func action(of route: VMURLRoute) -> FailedAction {
        let name = (try? commands.resolveEntry(route.selector).name) ?? route.selector.displayText
        return switch route {
        case .open: .open(name)
        case .reveal: .reveal(name)
        }
    }

    /// Puts a refusal of `action` where the person who clicked can read it.
    ///
    /// The library comes up first because that is what an alert is shown in:
    /// the app answers a link in every state it can be in — headless with only
    /// the status item up, or launching with no window built yet — and in both
    /// the refusal would otherwise wait, buffered, for a window the person has
    /// no reason to open, arriving stale whenever they next did.
    private func surface(_ refusal: CommandError, failing action: FailedAction) {
        prepareToSurface()
        summonLibrary()
        present(refusal, action)
    }
}
