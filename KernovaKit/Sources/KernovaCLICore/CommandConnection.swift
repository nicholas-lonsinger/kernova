import Foundation
import KernovaAppRegistry
import KernovaCommandModel

/// How a subcommand reaches the app.
enum CommandConnection {
    /// A client connected to the command socket of the Kernova this tool is
    /// inside, starting that app when it is not running and `launchIfNeeded`
    /// allows it.
    ///
    /// The launch comes up hidden and takes no focus, so a verb typed in a
    /// terminal answers without anything appearing in front of it. `--no-launch`
    /// is what turns that off, leaving a stopped app as the exit-9 refusal it
    /// was.
    ///
    /// - Throws: ``CLIFailure`` with ``CLIExitCode/unavailable`` when this copy
    ///   of the tool can reach no app at all — see ``enclosingApp()`` and
    ///   ``openIfRunning(_:)``; when the launch itself is refused; or when the
    ///   app does not answer in time.
    static func open(launchIfNeeded: Bool) throws -> VMCommandClient {
        let app = try enclosingApp()
        let socketPath = try socketPath(of: app)
        do {
            return try VMCommandClient(socketPath: socketPath)
        } catch let failure as CLIFailure {
            guard launchIfNeeded else { throw failure }
            return try launchAndConnect(app, at: socketPath)
        }
    }

    /// A client connected to the Kernova at `app` — the one this tool is
    /// inside, from ``enclosingApp()`` — when it is already running, or `nil`
    /// when it is not: for the verbs that have nothing to ask of an app that is
    /// not there.
    ///
    /// - Throws: ``CLIFailure`` with ``CLIExitCode/unavailable``, whether or not
    ///   the app is running, when this copy of the tool can reach no app: its
    ///   build is signed with no team, so it claims no app group, or `app`
    ///   cannot be looked up. That is a different answer from "there is
    ///   nothing to talk to".
    static func openIfRunning(_ app: URL) throws -> VMCommandClient? {
        let socketPath = try socketPath(of: app)
        return try? VMCommandClient(socketPath: socketPath)
    }

    /// The app this copy of the tool is inside, which is the one copy of
    /// Kernova it starts and reaches.
    ///
    /// - Throws: ``CLIFailure`` with ``CLIExitCode/unavailable`` for a copy of
    ///   the tool that is not inside an app.
    static func enclosingApp() throws -> URL {
        guard let app = EnclosingAppBundle.current else {
            throw CLIFailure(
                .unavailable,
                "This copy of kernova is not inside a Kernova.app, so it cannot reach the app. "
                    + "Install the tool from Kernova's Settings \u{2192} Advanced.")
        }
        return app
    }

    /// Runs one verb that answers with nothing, reporting whatever refusal it
    /// carries.
    static func perform(
        _ verb: VMCommandRequest.Verb, launchIfNeeded: Bool
    ) throws {
        let client = try open(launchIfNeeded: launchIfNeeded)
        defer { client.close() }
        _ = try client.send(verb).payload()
    }

    /// Where the socket of the app at `app` lives.
    private static func socketPath(of app: URL) throws -> String {
        do throws(KernovaAppGroup.CopyPathFailure) {
            return try KernovaAppGroup.socketPath(forAppBundle: app)
        } catch {
            switch error {
            case .noContainer:
                throw CLIFailure(
                    .unavailable,
                    "This build of Kernova is signed with no team, so kernova cannot reach the "
                        + "app: the two meet in an app-group container only a team-signed build is "
                        + "granted. Set DEVELOPMENT_TEAM in Config/Local.xcconfig and rebuild.")
            case .unresolvableBundle(let lookup):
                throw CLIFailure(
                    .unavailable,
                    "This copy of kernova could not look up the app it is inside, at "
                        + "\(app.path): \(lookup.description).")
            }
        }
    }

    /// Retries the connect to the socket of the app at `app` on
    /// ``ConnectBackoff``'s schedule, starting the app once none of the
    /// processes Launch Services held for it at the first attempt is running.
    ///
    /// A running process of the copy is the app, up or still coming up, and the
    /// connect is what waits for it. A second process started beside it would
    /// contend for the copy's `AppCopyClaim`, and the one that takes the claim
    /// is the one whose launch decides whether the app shows a window: this
    /// tool's is hidden.
    ///
    /// The first successful connect is the readiness signal; a launch Launch
    /// Services refused ends the wait early rather than spending the whole
    /// deadline on an app that is not coming.
    ///
    /// One deadline covers everything — waiting out a process on its way down
    /// and the registration Launch Services keeps for it, then waiting for the
    /// app to answer — so the number the refusal below names is the one a
    /// caller actually waits.
    private static func launchAndConnect(_ app: URL, at socketPath: String) throws -> VMCommandClient {
        let deadline = Date(timeIntervalSinceNow: ConnectBackoff.defaultDeadline)
        let registered = registeredProcessIdentifiers(ofBundleAt: app)
        var hasLaunched = false
        for delay in ConnectBackoff.delays() {
            guard Date() < deadline else { break }
            if !hasLaunched, !registered.contains(where: processIsRunning) {
                AppLaunch.launch(app, afterReleaseOf: registered, by: deadline)
                hasLaunched = true
            }
            Thread.sleep(forTimeInterval: delay)
            if let failure = AppLaunch.reportedFailure { throw failure }
            if let client = try? VMCommandClient(socketPath: socketPath) { return client }
        }
        throw CLIFailure(
            .unavailable,
            "Kernova \(hasLaunched ? "was started" : "is running") but did not answer within "
                + "\(Int(ConnectBackoff.defaultDeadline)) seconds.")
    }
}

extension VMCommandResponse.Result {
    /// The refusal for an answer whose shape no verb should ever produce.
    ///
    /// Reached only if the app answered a different verb than the one asked,
    /// which means the two are not the peers their protocol version claims.
    var unexpectedAnswer: CLIFailure {
        CLIFailure(.unavailable, "Kernova answered with something this tool did not ask for.")
    }
}
