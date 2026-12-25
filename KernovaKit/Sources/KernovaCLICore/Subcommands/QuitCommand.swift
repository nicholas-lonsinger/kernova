import ArgumentParser
import Foundation
import KernovaAppRegistry
import KernovaCommandModel

extension KernovaCommand {
    /// `kernova quit` — take Kernova down, saving whatever is running.
    struct Quit: GlobalOptionsCommand {
        /// What `kernova quit --help` says.
        static let configuration = CommandConfiguration(
            commandName: "quit",
            abstract: "Quit Kernova, saving any running virtual machines.",
            discussion: "Quitting a Kernova that is not running has already happened, so this is "
                + "the one verb that never starts it. Returns once Kernova has exited and macOS no "
                + "longer lists it, so it can be opened again straight away by any means. The wait "
                + "for macOS lasts at most \(Int(AppRegistryWait.defaultDeadline)) seconds after "
                + "Kernova exits. Fails, leaving Kernova running, when a virtual machine can't be "
                + "suspended.")

        /// The options every subcommand carries. Quit acts on none of them; it
        /// carries the group so every verb accepts the same flags.
        @OptionGroup var options: GlobalOptions

        /// Quits the app and returns once it has exited and Launch Services has
        /// let it go, or reports success when there is none to quit.
        func run() throws {
            let app = try CommandConnection.enclosingApp()
            guard let client = try CommandConnection.openIfRunning(app) else { return }
            defer { client.close() }
            try client.post(.quit)
            let answer = try client.nextFrame()
            try Self.outcome(for: answer)
            // `ok` means every VM was saved, not that the process has exited.
            // Exiting here would let `kernova quit && kernova start x` reach
            // the dying instance, or spend the whole connect deadline against
            // one on its way out.
            if answer != nil { try Self.awaitExit(of: client) }
            // An expired wait is still a successful quit: Kernova has exited,
            // and only the reopen the wait clears the way for is not promised.
            AppRegistryWait.awaitDeregistration(ofBundleAt: app)
        }

        /// Reads the answer a quit gets, treating end-of-stream as success.
        ///
        /// A client can find the connection closed before the app's `ok` reaches
        /// it — the process it asked to leave is leaving. Only an answer that
        /// carries an error is one.
        static func outcome(for answer: VMCommandResponse?) throws {
            guard let answer else { return }
            _ = try answer.payload()
        }

        /// Blocks until the app closes the connection, which the kernel does
        /// when the process exits — nothing in the app closes the command
        /// socket earlier, so the hang-up means the process is gone.
        ///
        /// Anything the app says in the meantime is read and dropped: the quit
        /// has succeeded, and the only thing left to wait for is the socket
        /// going away.
        static func awaitExit(of client: VMCommandClient) throws {
            while try client.nextFrame() != nil {}
        }
    }
}
