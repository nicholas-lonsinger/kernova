import ArgumentParser
import Foundation
import KernovaCommandModel

extension WaitCondition: ExpressibleByArgument {}

extension KernovaCommand {
    /// `kernova wait <vm> --until <condition>` — block until a VM gets there.
    struct Wait: VerbCommand {
        /// What `kernova wait --help` says.
        static let configuration = CommandConfiguration(
            commandName: "wait",
            abstract: "Block until a virtual machine reaches a state.",
            discussion: "Race-free against a virtual machine already in the state: the app reads the "
                + "state in the step that starts watching it, so nothing can land in between and be "
                + "missed."
                + "\n\nA wait not met within --timeout exits 7. Whatever it waits for, it exits 1 "
                + "when the virtual machine fails while it runs, carrying what Kernova reported "
                + "\u{2014} a failure recorded before the wait starts does not end it, since the "
                + "virtual machine can be started again from there, nor does a session that stops "
                + "with an error while a restart waits on it, which Kernova starts again in that "
                + "step \u{2014} and 3 when the virtual machine leaves the library."
                + "\n\n--until running is met once the guest is executing with no operation "
                + "holding the virtual machine."
                + "\n\n--until stopped is met once the virtual machine is at rest, stopped, with "
                + "no operation holding it: not while an operation still holds one that reads "
                + "stopped, nor by a restart, whose step that powers the guest off starts it again "
                + "\u{2014} `kernova restart` returns once Kernova has started it again. One at rest "
                + "anywhere else \u{2014} suspended or not yet booted \u{2014} or that another copy "
                + "of Kernova is using is not stopped, and the wait exits 7 at its timeout."
                + "\n\n--until agent is met once a guest agent is connected and up to date with "
                + "the one this Kernova bundles."
                + "\n\n--until address " + addressWait
                + " `kernova ip --wait` prints the address it waited for.")

        /// What a wait for an address does, from its verb on — the contract
        /// `kernova ip --help` states too.
        static let addressWait =
            "waits until the Mac has seen the guest use an address on its network since the "
            + "virtual machine started. That can be before the guest answers on it; "
            + "`kernova wait --until agent` waits for a guest that has booted. While another "
            + "virtual machine keeps the network up, one restarted, or stopped and started, can "
            + "report the address its guest used before it went down, before it is back."
            + "\n\nA wait for an address exits 5 at once for a virtual machine that is not "
            + "running \u{2014} stopped, suspended or not yet booted \u{2014} or that Kernova can see no "
            + "address for, as for one that is bridged, and 6 at once for one another copy of "
            + "Kernova is using. One under way also exits 5 when its virtual machine comes to "
            + "rest. One an operation holds, such as starting, restoring or setting up, is "
            + "waited for."

        /// Which virtual machine, by name or identifier.
        @Argument(help: "The virtual machine's name or identifier.", completion: CompletionSource.vm)
        var vm: String

        /// The state to wait for.
        @Option(name: .long, help: "The state to wait for: running, stopped, agent, or address.")
        var until: WaitCondition

        /// How long to wait before giving up.
        @Option(name: .long, help: "Seconds to wait before giving up.")
        var timeout: Double = CommandTimeout.waitDefault

        /// The options every subcommand carries.
        @OptionGroup var options: GlobalOptions

        /// Refuses a deadline that names no wait.
        func validate() throws {
            try TimeoutOption.validate(timeout)
        }

        /// The request this command line stands for.
        func verb() throws -> VMCommandRequest.Verb {
            .wait(
                try SelectorParsing.selector(from: vm, forcingID: options.id), until: until,
                timeout: timeout)
        }

        /// Waits, or refuses with what stood in the way.
        func run() throws {
            try answer { answered in
                guard case .info = answered else { throw answered.unexpectedAnswer }
            }
        }
    }
}
