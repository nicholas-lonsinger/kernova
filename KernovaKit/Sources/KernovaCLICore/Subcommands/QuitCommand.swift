import ArgumentParser
import Foundation
import KernovaCommandModel

extension KernovaCommand {
    /// `kernova quit` — take Kernova down, saving whatever is running.
    struct Quit: GlobalOptionsCommand {
        /// What `kernova quit --help` says.
        static let configuration = CommandConfiguration(
            commandName: "quit",
            abstract: "Quit Kernova, saving any running virtual machines.",
            discussion: "Quitting a Kernova that is not running has already happened, so this is "
                + "the one verb that never starts it. Returns once Kernova has exited. macOS can "
                + "go on listing the app for a moment after that: another kernova command waits "
                + "it out, but opening Kernova straight afterwards any other way, such as with "
                + "`open -a`, can fail.")

        /// The options every subcommand carries. Quit acts on none of them; it
        /// carries the group so every verb accepts the same flags.
        @OptionGroup var options: GlobalOptions

        /// Quits the app and returns once it has gone, or reports success when
        /// there is none to quit.
        func run() throws {
            let app = try CommandConnection.enclosingApp()
            guard let client = try CommandConnection.openIfRunning(app) else { return }
            defer { client.close() }
            try client.post(.quit)
            let answer = try client.nextFrame()
            try Self.outcome(for: answer)
            // `ok` only means the quit was accepted — the save pass still has to
            // run. Exiting here would let `kernova quit && kernova start x`
            // reach the dying instance, or spend the whole connect deadline
            // against one on its way out.
            if answer != nil { try Self.awaitExit(of: client) }
        }

        /// Reads the answer a quit gets, treating end-of-stream as success.
        ///
        /// The app encodes its `ok` before termination begins, but a client can
        /// still find the connection closed first — the process it just asked
        /// to leave is leaving. Only an answer that carries a refusal is one.
        static func outcome(for answer: VMCommandResponse?) throws {
            guard let answer else { return }
            _ = try answer.payload()
        }

        /// Blocks until the app closes the connection, which the kernel does
        /// when the process exits — nothing in the app closes the command
        /// socket earlier, so the hang-up means the process is gone.
        ///
        /// Anything the app says in the meantime is read and dropped: the quit
        /// has been accepted, and the only thing left to wait for is the socket
        /// going away.
        static func awaitExit(of client: VMCommandClient) throws {
            while try client.nextFrame() != nil {}
        }
    }
}
