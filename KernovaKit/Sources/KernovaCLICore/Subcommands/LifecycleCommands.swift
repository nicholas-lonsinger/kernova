import ArgumentParser
import Foundation
import KernovaCommandModel

extension KernovaCommand {
    /// How `kernova stop` and `kernova restart` take the guest down.
    ///
    /// Each case is the flag spelling, so the three read as the menu's Stop,
    /// Stop Anyway and Force Stop.
    enum StopMethod: String, EnumerableFlag {
        /// Ask the guest to shut itself down.
        case normal
        /// Shut a macOS guest down without waiting for apps.
        case anyway
        /// Terminate the guest immediately, losing anything in it that isn’t saved to disk.
        case force

        /// The wire disposition this method names.
        var disposition: StopDisposition {
            switch self {
            case .normal: .graceful
            case .anyway: .anyway
            case .force: .force
            }
        }

        /// The flag a group action refuses, `nil` for the default.
        var singleVMFlag: String? {
            switch self {
            case .normal: nil
            case .anyway: "--anyway"
            case .force: "--force"
            }
        }

        /// What each flag's help says.
        static func help(for value: StopMethod) -> ArgumentHelp? {
            switch value {
            case .normal: "Ask the guest to shut down."
            case .anyway:
                "Shut a macOS guest down without waiting for apps. Apps still open quit without asking to save."
            case .force: "Terminate the guest immediately, losing \(StopDisposition.forceLoss)."
            }
        }
    }

    /// `kernova start <vm>` — bring a guest up.
    struct Start: VerbCommand {
        /// What `kernova start --help` says.
        static let configuration = CommandConfiguration(
            commandName: "start",
            abstract: "Start a virtual machine.",
            discussion: "Nothing is brought in front of you; `kernova open` is the verb that puts "
                + "a display there.\n\nA virtual machine that still owes its guest setup — a "
                + "macOS install, or a Linux installer image to fetch — returns once that setup "
                + "has begun, and it carries on afterwards. `kernova wait <vm> --until running` "
                + "is what a script watches it with.\n\nA virtual machine that creates a macOS account on its "
                + "first boot is started in Kernova, which asks for the account's password in a "
                + "sheet. This tool takes no password, because it runs in the App Sandbox, which "
                + "denies turning terminal echo off, and such a start exits 5.\n\nA virtual "
                + "machine with the same machine ID as one that is active is refused. With Offer "
                + "to start duplicate machine IDs anyway on in Kernova\u{2019}s Settings, --yes "
                + "starts it anyway, and so does no flag while Kernova\u{2019}s question is "
                + "turned off, with Don\u{2019}t ask again on it or in Settings \u{25B8} "
                + "Reminders.\n\nA virtual machine whose MAC address another active one "
                + "uses on the same network is refused, printing the commands that change its "
                + "network first where it can take them.\n\nWith --smart-group or --folder, starts each "
                + "virtual machine in the group that can be started or resumed, one after another, "
                + "and prints a line for each. One whose start would ask something — a "
                + "confirmation or its account's password — or would begin its guest setup is skipped, and a group start exits 10 when it leaves any it "
                + "could act on undone.")

        /// Which virtual machine, by name or identifier; `nil` for a group.
        @Argument(
            help: "The virtual machine's name or identifier, unless a group is named instead.",
            completion: CompletionSource.vm)
        var vm: String?

        /// The group whose virtual machines the verb acts on instead.
        @OptionGroup var groups: GroupTargetOptions

        /// Cold-boot a stopped macOS guest into macOS Recovery.
        @Flag(name: .long, help: "Cold-boot a macOS guest into Recovery.")
        var recovery = false

        /// The options every subcommand carries.
        @OptionGroup var options: GlobalOptions

        /// Refuses a line naming both a virtual machine and a group, or
        /// neither, and a group start given a flag for one virtual machine.
        func validate() throws {
            try groups.validateTarget(
                vm: vm,
                singleVMFlags: [
                    recovery ? "--recovery" : nil,
                    options.yes ? "--yes" : nil,
                ].compactMap(\.self))
        }

        /// The request this command line stands for.
        func verb() throws -> VMCommandRequest.Verb {
            if let group = groups.target { return .groupAction(.start, group: group, timeout: nil) }
            return .start(
                try SelectorParsing.selector(from: vm ?? "", forcingID: options.id),
                recovery: recovery, consent: options.consent)
        }

        /// Starts the VM, or every one in the group.
        func run() throws {
            if groups.target != nil { try performGroupAction() } else { try perform() }
        }
    }

    /// `kernova stop <vm>` — take a guest down.
    struct Stop: VerbCommand {
        /// What `kernova stop --help` says.
        static let configuration = CommandConfiguration(
            commandName: "stop",
            abstract: "Stop a virtual machine.",
            discussion: "Returns once the guest has been asked to shut down, which it answers its "
                + "own way. --timeout then waits up to that many seconds for its session to end "
                + "\u{2014} by the shutdown or anything else \u{2014} and exits 7, leaving the "
                + "virtual machine as it is, when it has not; --force is the escalation from there. "
                + "--force waits for the termination to finish; with --timeout it exits 7 "
                + "when it hasn\u{2019}t, printing the command that ends the virtual "
                + "machine\u{2019}s process."
                + "\n\n--timeout and --force return once the session has ended, before an Ephemeral "
                + "virtual machine\u{2019}s return to its baseline, which follows: `kernova info` "
                + "shows Reverting to Baseline as its status until it is back, then Stopped, or "
                + "Suspended on a baseline taken while it ran; in --format json, state.operation "
                + "reads revertingToBaseline until then and state.status where it rests. `kernova "
                + "wait <vm> --until stopped` returns once it is back Stopped; back Suspended, it "
                + "is not stopped, and that wait exits 7 at its timeout. A start sent meanwhile "
                + "waits for the return. A suspended virtual machine\u{2019}s stop discards "
                + "its saved state instead, an Ephemeral one\u{2019}s by returning to its baseline, "
                + "and returns once that is done."
                + "\n\nA paused guest can\u{2019}t receive the request, so its stop is refused, "
                + "naming `kernova resume` as the step to take first."
                + "\n\n--anyway takes a macOS guest whose Kernova agent is installed \u{201C}For "
                + "everyone\u{201D} and connected; any other guest refuses it."
                + "\n\nWith --smart-group or --folder, stops each running guest in the group this "
                + "way, --timeout included, all at once, and prints a line for each: that it "
                + "was asked to shut down, or with --timeout, that its session ended or that it did "
                + "not power off in time. A paused or suspended virtual machine is skipped, since a paused one "
                + "takes a resume first and a suspended one\u{2019}s stop discards its saved state, "
                + "and a group stop exits 10 when it leaves any it could act on undone, one still "
                + "up at its timeout included.")

        /// Which virtual machine, by name or identifier; `nil` for a group.
        @Argument(
            help: "The virtual machine's name or identifier, unless a group is named instead.",
            completion: CompletionSource.vm)
        var vm: String?

        /// The group whose virtual machines the verb acts on instead.
        @OptionGroup var groups: GroupTargetOptions

        /// How the stop should reach the guest.
        @Flag(exclusivity: .exclusive)
        var method: StopMethod = .normal

        /// How long to wait for the session to end, or `nil` to return
        /// without waiting.
        @Option(name: .long, help: "Seconds to wait for its session to end before giving up.")
        var timeout: Double?

        /// The options every subcommand carries.
        @OptionGroup var options: GlobalOptions

        /// Refuses a deadline that names no wait, a line naming both a
        /// virtual machine and a group or neither, and a group stop given a
        /// flag for one virtual machine.
        func validate() throws {
            try TimeoutOption.validate(timeout)
            try groups.validateTarget(
                vm: vm, singleVMFlags: [method.singleVMFlag, options.yes ? "--yes" : nil].compactMap(\.self))
        }

        /// The request this command line stands for.
        func verb() throws -> VMCommandRequest.Verb {
            if let group = groups.target { return .groupAction(.stop, group: group, timeout: timeout) }
            return .stop(
                try SelectorParsing.selector(from: vm ?? "", forcingID: options.id),
                disposition: method.disposition, consent: options.consent, timeout: timeout)
        }

        /// Stops the VM, or every running one in the group.
        func run() throws {
            if groups.target != nil { try performGroupAction() } else { try perform() }
        }
    }

    /// `kernova suspend <vm>` — save the session to the bundle.
    struct Suspend: VerbCommand {
        /// What `kernova suspend --help` says.
        static let configuration = CommandConfiguration(
            commandName: "suspend",
            abstract: "Save a running guest's session and stop it.",
            discussion: "With --smart-group or --folder, suspends each running or paused guest in the "
                + "group, one after another, and prints a line for each; a group suspend exits 10 "
                + "when it leaves any it could act on undone.")

        /// Which virtual machine, by name or identifier; `nil` for a group.
        @Argument(
            help: "The virtual machine's name or identifier, unless a group is named instead.",
            completion: CompletionSource.vm)
        var vm: String?

        /// The group whose virtual machines the verb acts on instead.
        @OptionGroup var groups: GroupTargetOptions

        /// The options every subcommand carries.
        @OptionGroup var options: GlobalOptions

        /// Refuses a line naming both a virtual machine and a group, or
        /// neither.
        func validate() throws {
            try groups.validateTarget(vm: vm, singleVMFlags: options.yes ? ["--yes"] : [])
        }

        /// The request this command line stands for.
        func verb() throws -> VMCommandRequest.Verb {
            if let group = groups.target { return .groupAction(.suspend, group: group, timeout: nil) }
            return .suspend(try SelectorParsing.selector(from: vm ?? "", forcingID: options.id))
        }

        /// Suspends the VM, or every running one in the group.
        func run() throws {
            if groups.target != nil { try performGroupAction() } else { try perform() }
        }
    }

    /// `kernova pause <vm>` — hold the guest in memory.
    struct Pause: VerbCommand {
        /// What `kernova pause --help` says.
        static let configuration = CommandConfiguration(
            commandName: "pause",
            abstract: "Pause a running guest, holding it in memory.")

        /// Which virtual machine, by name or identifier.
        @Argument(help: "The virtual machine's name or identifier.", completion: CompletionSource.vm)
        var vm: String

        /// The options every subcommand carries.
        @OptionGroup var options: GlobalOptions

        /// The request this command line stands for.
        func verb() throws -> VMCommandRequest.Verb {
            .pause(try SelectorParsing.selector(from: vm, forcingID: options.id))
        }

        /// Pauses the VM.
        func run() throws {
            try perform()
        }
    }

    /// `kernova resume <vm>` — let a paused or suspended guest run again.
    struct Resume: VerbCommand {
        /// What `kernova resume --help` says.
        static let configuration = CommandConfiguration(
            commandName: "resume",
            abstract: "Resume a paused guest, or read a suspended session back.",
            discussion: "Nothing is brought in front of you; `kernova open` is the verb that puts "
                + "a display there.")

        /// Which virtual machine, by name or identifier.
        @Argument(help: "The virtual machine's name or identifier.", completion: CompletionSource.vm)
        var vm: String

        /// The options every subcommand carries.
        @OptionGroup var options: GlobalOptions

        /// The request this command line stands for.
        func verb() throws -> VMCommandRequest.Verb {
            .resume(
                try SelectorParsing.selector(from: vm, forcingID: options.id),
                consent: options.consent)
        }

        /// Resumes the VM.
        func run() throws {
            try perform()
        }
    }

    /// `kernova restart <vm>` — shut down and start again.
    struct Restart: VerbCommand {
        /// What `kernova restart --help` says.
        static let configuration = CommandConfiguration(
            commandName: "restart",
            abstract: "Shut a guest down and start it again.",
            discussion: "Starts the virtual machine again once its session has ended, and returns "
                + "once that start has completed. Nothing is brought in front of you, as with "
                + "`start`; `kernova open` is the verb that puts a display there. --timeout bounds "
                + "the wait for the session to end: a guest still up when it expires exits 7 and "
                + "is not started again. `kernova cancel-restart`, or another stop, suspend or "
                + "revert of the virtual machine, withdraws the start, and the restart exits 1. A virtual "
                + "machine with the same machine ID as one that is active is refused before the "
                + "guest goes down, unless --yes starts it anyway where Kernova's Settings allow; "
                + "there, no flag is needed while Kernova\u{2019}s question is turned off, with "
                + "Don\u{2019}t ask again on it or in Settings \u{25B8} Reminders. "
                + "One whose MAC address another active one uses on the same network is refused "
                + "there too, printing the command that moves it to a network of its own where it "
                + "can take it."
                + "\n\n--force terminates the guest instead of asking it to shut down, and "
                + "--anyway shuts a macOS guest down without waiting for apps; each asks for --yes, "
                + "as `kernova stop` does. --anyway takes a macOS guest whose Kernova agent is "
                + "installed \u{201C}For everyone\u{201D} and connected; any other guest refuses it."
                + "\n\nWith --smart-group or --folder, restarts every running guest in the group "
                + "at once, each this way, --timeout included, and once each one\u{2019}s start has "
                + "completed, failed or been withdrawn, prints a line for each; without --timeout, a "
                + "guest that never shuts down holds the report, not the others\u{2019} restarts. A "
                + "paused or suspended virtual machine is skipped, as a group stop skips it; one "
                + "whose restart would ask something first is skipped too. One whose start was "
                + "withdrawn is reported, not left undone, and a group restart exits 10 when it "
                + "leaves any it could act on undone, one still up at its timeout included.")

        /// Which virtual machine, by name or identifier; `nil` for a group.
        @Argument(
            help: "The virtual machine's name or identifier, unless a group is named instead.",
            completion: CompletionSource.vm)
        var vm: String?

        /// The group whose virtual machines the verb acts on instead.
        @OptionGroup var groups: GroupTargetOptions

        /// How the guest goes down before it starts again.
        @Flag(exclusivity: .exclusive)
        var method: StopMethod = .normal

        /// How long to wait for the session to end, or `nil` to wait as long
        /// as it takes.
        @Option(name: .long, help: "Seconds to wait for its session to end before giving up.")
        var timeout: Double?

        /// The options every subcommand carries.
        @OptionGroup var options: GlobalOptions

        /// Refuses a deadline that names no wait, a line naming both a
        /// virtual machine and a group or neither, and a group restart given a
        /// flag for one virtual machine.
        func validate() throws {
            try TimeoutOption.validate(timeout)
            try groups.validateTarget(
                vm: vm, singleVMFlags: [method.singleVMFlag, options.yes ? "--yes" : nil].compactMap(\.self))
        }

        /// The request this command line stands for.
        func verb() throws -> VMCommandRequest.Verb {
            if let group = groups.target { return .groupAction(.restart, group: group, timeout: timeout) }
            return .restart(
                try SelectorParsing.selector(from: vm ?? "", forcingID: options.id),
                disposition: method.disposition, timeout: timeout, consent: options.consent)
        }

        /// Restarts the VM, or every running one in the group.
        func run() throws {
            if groups.target != nil { try performGroupAction() } else { try perform() }
        }
    }

    /// `kernova cancel-restart <vm>` — withdraw the start a restart owes.
    struct CancelRestart: VerbCommand {
        /// What `kernova cancel-restart --help` says.
        static let configuration = CommandConfiguration(
            commandName: "cancel-restart",
            abstract: "Cancel the restart a virtual machine is waiting on.",
            discussion: "Kernova no longer starts the virtual machine again when its guest shuts "
                + "down, and a `kernova restart` waiting on it exits 1. The guest is sent nothing: "
                + "the shutdown request it already has still stands, so it may still shut down, and "
                + "the virtual machine stays where that leaves it. An Ephemeral virtual machine "
                + "then returns to its baseline, so its cancel refuses without --yes. A virtual "
                + "machine with no restart pending refuses, and so does one whose restart Kernova "
                + "is still sending the shutdown request for, or terminating for a --force "
                + "restart.")

        /// Which virtual machine, by name or identifier.
        @Argument(help: "The virtual machine's name or identifier.", completion: CompletionSource.vm)
        var vm: String

        /// The options every subcommand carries.
        @OptionGroup var options: GlobalOptions

        /// The request this command line stands for.
        func verb() throws -> VMCommandRequest.Verb {
            .cancelRestart(
                try SelectorParsing.selector(from: vm, forcingID: options.id), consent: options.consent)
        }

        /// Withdraws the restart.
        func run() throws {
            try perform()
        }
    }

    /// `kernova reconnect-network <vm>` — try a running guest's network again.
    struct ReconnectNetwork: VerbCommand {
        /// What `kernova reconnect-network --help` says.
        static let configuration = CommandConfiguration(
            commandName: "reconnect-network",
            abstract: "Have Kernova try a running virtual machine's network again.",
            discussion: "Tries the network the virtual machine is set to use at once, with a fresh "
                + "series of attempts, as Reconnect in its Network settings does, and returns without "
                + "waiting for it to connect. `kernova info` says whether it is connected, and "
                + "`kernova ip --wait` waits until Kernova has seen the guest use an address. One "
                + "already connected to that network stays as it is. A virtual machine that is not "
                + "running refuses, a paused one included: Kernova tries its network again as it "
                + "resumes. So does one whose network mode is None.")

        /// Which virtual machine, by name or identifier.
        @Argument(help: "The virtual machine's name or identifier.", completion: CompletionSource.vm)
        var vm: String

        /// The options every subcommand carries.
        @OptionGroup var options: GlobalOptions

        /// The request this command line stands for.
        func verb() throws -> VMCommandRequest.Verb {
            .reconnectNetwork(try SelectorParsing.selector(from: vm, forcingID: options.id))
        }

        /// Asks for the reconnect.
        func run() throws {
            try perform()
        }
    }

    /// `kernova cancel-setup <vm>` — interrupt the guest setup a first start
    /// began.
    struct CancelSetup: VerbCommand {
        /// What `kernova cancel-setup --help` says.
        static let configuration = CommandConfiguration(
            commandName: "cancel-setup",
            abstract: "Cancel the guest setup a virtual machine is running.",
            discussion: "Interrupts the download, verification or install the virtual machine's "
                + "first start is running, and returns once the cancel is taken, while the setup "
                + "may still be ending. The virtual machine and its bundle are kept, and its next "
                + "start begins its guest setup again. Refuses without --yes, saying what becomes "
                + "of the step it interrupts. A virtual machine with no guest setup running "
                + "refuses.")

        /// Which virtual machine, by name or identifier.
        @Argument(help: "The virtual machine's name or identifier.", completion: CompletionSource.vm)
        var vm: String

        /// The options every subcommand carries.
        @OptionGroup var options: GlobalOptions

        /// The request this command line stands for.
        func verb() throws -> VMCommandRequest.Verb {
            .cancelGuestSetup(
                try SelectorParsing.selector(from: vm, forcingID: options.id),
                consent: options.consent)
        }

        /// Cancels the setup.
        func run() throws {
            try perform()
        }
    }

    /// `kernova open <vm>` — put the guest's display in front of the user.
    struct Open: VerbCommand {
        /// What `kernova open --help` says.
        ///
        /// What somebody at the machine types when they want to see the
        /// guest, so it refuses a virtual machine with no display to bring
        /// forward.
        static let configuration = CommandConfiguration(
            commandName: "open",
            abstract: "Bring a running guest's display to the front.")

        /// Which virtual machine, by name or identifier.
        @Argument(help: "The virtual machine's name or identifier.", completion: CompletionSource.vm)
        var vm: String

        /// The options every subcommand carries.
        @OptionGroup var options: GlobalOptions

        /// The request this command line stands for.
        func verb() throws -> VMCommandRequest.Verb {
            .open(try SelectorParsing.selector(from: vm, forcingID: options.id))
        }

        /// Surfaces the VM's display.
        func run() throws {
            try perform()
        }
    }

    /// `kernova reveal <vm>` — put the virtual machine in front of the user,
    /// whatever state it is in.
    struct Reveal: VerbCommand {
        /// What `kernova reveal --help` says.
        static let configuration = CommandConfiguration(
            commandName: "reveal",
            abstract: "Bring a virtual machine to the front in Kernova, whatever state it is in.",
            discussion: "The guest's display comes forward where `kernova open` would bring it; "
                + "any other virtual machine is selected in the library.")

        /// Which virtual machine, by name or identifier.
        @Argument(help: "The virtual machine's name or identifier.", completion: CompletionSource.vm)
        var vm: String

        /// The options every subcommand carries.
        @OptionGroup var options: GlobalOptions

        /// The request this command line stands for.
        func verb() throws -> VMCommandRequest.Verb {
            .reveal(try SelectorParsing.selector(from: vm, forcingID: options.id))
        }

        /// Surfaces the VM's display, else its library row.
        func run() throws {
            try perform()
        }
    }
}
