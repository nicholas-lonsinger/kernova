import ArgumentParser
import Foundation
import KernovaCommandModel
import KernovaConsole

extension KernovaCommand {
    /// What `kernova clone` makes of the source.
    ///
    /// Neither flag follows Kernova's own clone preference, which is why this
    /// carries no third case: "whatever the app is set to" is the absence of a
    /// flag, not a flag of its own.
    enum CloneOutcomeFlag: String, EnumerableFlag {
        case newMachine
        case exactCopy

        /// The wire outcome this flag names.
        var outcome: CloneOutcome {
            switch self {
            case .newMachine: .newMachine
            case .exactCopy: .exactCopy
            }
        }

        /// What each flag's help says.
        static func help(for value: CloneOutcomeFlag) -> ArgumentHelp? {
            switch value {
            case .newMachine:
                ArgumentHelp(
                    "Give the clone its own machine identity and MAC address, so both can run at once, "
                        + "with no snapshots and Ephemeral Mode off. One made from a suspended, paused "
                        + "or running virtual machine starts as if after a power loss. Not offered "
                        + "for a guest running macOS 12 or earlier.")
            case .exactCopy:
                ArgumentHelp(
                    "Keep the source's machine identity and MAC address, and carry its snapshots, "
                        + "Ephemeral Mode and display preferences but not start at launch. The two "
                        + "never run on the same network at once, and run at once only when one is "
                        + "started anyway.")
            }
        }
    }

    /// `kernova clone <vm>` — copy a virtual machine into a second one.
    struct Clone: GlobalOptionsCommand {
        /// What `kernova clone --help` says.
        static let configuration = CommandConfiguration(
            commandName: "clone",
            abstract: "Copy a virtual machine into a new one.",
            discussion: "Returns once the copy has finished, printing the new virtual machine the "
                + "way `list` prints one row; --no-wait returns as soon as the copy has started, "
                + "printing the row while it is still being written. Without --new-machine or "
                + "--exact-copy the clone follows Kernova's own clone preference.")

        /// Which virtual machine, by name or identifier.
        @Argument(help: "The virtual machine's name or identifier.", completion: CompletionSource.vm)
        var vm: String

        /// What the clone is of its source; absent follows the app's
        /// preference.
        @Flag(exclusivity: .exclusive)
        var outcome: CloneOutcomeFlag?

        /// Return as soon as the copy has started.
        @Flag(name: .long, help: "Return without waiting for the copy to finish.")
        var noWait = false

        /// The options every subcommand carries.
        @OptionGroup var options: GlobalOptions

        /// The one request this command line stands for — the wait for the copy
        /// included, unless `--no-wait`.
        func request() throws -> VMCommandRequest.Verb {
            .clone(
                try SelectorParsing.selector(from: vm, forcingID: options.id),
                outcome: outcome?.outcome,
                waitForOutcome: !noWait)
        }

        /// Clones the VM and writes the row the copy produced.
        func run() throws {
            let request = try request()
            let client = try CommandConnection.open(launchIfNeeded: !options.noLaunch)
            defer { client.close() }
            let answer = try client.send(request).payload()
            guard case .summary(let row) = answer else { throw answer.unexpectedAnswer }
            try PreparingCopy.write(row, options: options)
        }
    }

    /// `kernova import <path>` — copy a bundle on this Mac into the library.
    struct Import: GlobalOptionsCommand {
        /// What `kernova import --help` says.
        static let configuration = CommandConfiguration(
            commandName: "import",
            abstract: "Copy a virtual machine bundle into the library.",
            discussion: "The bundle at <path> is copied and the original left where it is. When "
                + "the path is not one Kernova may already read, it asks for permission on this "
                + "Mac's screen and this command waits for the answer. The copy starts once "
                + "Kernova can read the bundle, which can wait while another app is writing it. "
                + "Returns once the copy has finished, printing the imported virtual machine the "
                + "way `list` prints one row; --no-wait returns as soon as the copy has started. "
                + "--timeout bounds the whole wait, the permission answer included, and exits 7 "
                + "when it runs out — a copy already under way finishes in Kernova, the way "
                + "--no-wait leaves it, and an import whose copy hasn't started ends.")

        /// The bundle to copy, as this Mac names it.
        @Argument(
            help: "The path of the virtual machine bundle to import.",
            completion: .file(extensions: [VMBundleFormat.fileExtension]))
        var path: String

        /// Return as soon as the copy has started.
        @Flag(name: .long, help: "Return without waiting for the copy to finish.")
        var noWait = false

        /// How long to wait before giving up; absent waits as long as it takes,
        /// which is what a person answering the permission panel needs.
        @Option(name: .long, help: "Seconds to wait before giving up.")
        var timeout: Double?

        /// The options every subcommand carries.
        @OptionGroup var options: GlobalOptions

        /// Refuses a deadline that names no wait.
        func validate() throws {
            try TimeoutOption.validate(timeout)
        }

        /// Imports the bundle and writes the row the copy produced.
        func run() throws {
            let client = try CommandConnection.open(launchIfNeeded: !options.noLaunch)
            defer { client.close() }
            let row = try PreparingCopy.importing(
                PathParsing.wirePath(for: path), waitingForTheCopy: !noWait, within: timeout,
                on: client)
            try PreparingCopy.write(row, options: options)
        }
    }

    /// `kernova cancel-copy <vm>` — stop a create, clone or import still being
    /// written.
    struct CancelCopy: VerbCommand {
        /// What `kernova cancel-copy --help` says.
        static let configuration = CommandConfiguration(
            commandName: "cancel-copy",
            abstract: "Cancel a new virtual machine that a clone, import or create is still writing.",
            discussion: "<vm> is the new virtual machine, the one `kernova list` shows as "
                + "Creating, Cloning or Importing, not the one it is cloned from. Its copy is stopped and what it has "
                + "written is removed, so it leaves the library; a `kernova clone` or `kernova "
                + "import` waiting for it exits 1. Returns once the cancel is requested, without "
                + "waiting for the removal. Refuses without --yes. Any other virtual machine "
                + "refuses, a clone's source included; once the new one's copy has finished, "
                + "`kernova delete` is the verb that removes it.")

        /// Which new virtual machine, by name or identifier.
        @Argument(
            help: "The new virtual machine's name or identifier, as `kernova list` shows it while Preparing.",
            completion: CompletionSource.vm)
        var vm: String

        /// The options every subcommand carries.
        @OptionGroup var options: GlobalOptions

        /// The request this command line stands for.
        func verb() throws -> VMCommandRequest.Verb {
            .cancelPreparing(
                try SelectorParsing.selector(from: vm, forcingID: options.id),
                consent: options.consent)
        }

        /// Cancels the copy.
        func run() throws {
            try perform()
        }
    }

    /// `kernova rename <vm> <new-name>` — change a virtual machine's label.
    struct Rename: VerbCommand {
        /// What `kernova rename --help` says.
        static let configuration = CommandConfiguration(
            commandName: "rename",
            abstract: "Rename a virtual machine.",
            discussion: "A name is a virtual machine's own in the library, ignoring case, so one "
                + "another virtual machine already goes by is refused, as is one that spells an "
                + "identifier.")

        /// Which virtual machine, by name or identifier.
        @Argument(help: "The virtual machine's name or identifier.", completion: CompletionSource.vm)
        var vm: String

        /// What to call it instead.
        @Argument(help: "The new name.")
        var newName: String

        /// The options every subcommand carries.
        @OptionGroup var options: GlobalOptions

        /// The request this command line stands for.
        func verb() throws -> VMCommandRequest.Verb {
            .rename(
                try SelectorParsing.selector(from: vm, forcingID: options.id), newName: newName)
        }

        /// Renames the VM.
        func run() throws {
            try perform()
        }
    }

    /// `kernova delete <vm>` — take a virtual machine out of the library.
    struct Delete: VerbCommand {
        /// What `kernova delete --help` says.
        static let configuration = CommandConfiguration(
            commandName: "delete",
            abstract: "Delete a virtual machine.",
            discussion: "Moves the virtual machine's bundle to the Trash, leaving external files "
                + "it points at where they are; --permanent deletes the bundle outright instead. "
                + "Refuses without --yes, because the bundle is everything the virtual machine "
                + "is.")

        /// Which virtual machine, by name or identifier.
        @Argument(help: "The virtual machine's name or identifier.", completion: CompletionSource.vm)
        var vm: String

        /// Delete the bundle outright rather than moving it to the Trash.
        @Flag(name: .long, help: "Delete the bundle immediately, bypassing the Trash.")
        var permanent = false

        /// The options every subcommand carries.
        @OptionGroup var options: GlobalOptions

        /// The request this command line stands for.
        func verb() throws -> VMCommandRequest.Verb {
            // External attachments are left alone: naming which files to take
            // with it is a choice the app's own sheet gathers, and a terminal
            // that cannot show what would go should not decide it silently.
            .delete(
                try SelectorParsing.selector(from: vm, forcingID: options.id),
                permanently: permanent, alsoRemoving: [], consent: options.consent)
        }

        /// Deletes the VM.
        func run() throws {
            try perform()
        }
    }

    /// `kernova show-in-finder <vm>` — select the bundle in the Finder.
    struct ShowInFinder: VerbCommand {
        /// What `kernova show-in-finder --help` says.
        ///
        /// The Finder is what comes forward, not Kernova: this answers where
        /// the virtual machine lives, which is a question about a file.
        static let configuration = CommandConfiguration(
            commandName: "show-in-finder",
            abstract: "Select a virtual machine's bundle in the Finder.",
            discussion: "A virtual machine still being copied has no bundle to select — its "
                + "files are written under a staging path and published when the copy finishes — "
                + "so it refuses until then.")

        /// Which virtual machine, by name or identifier.
        @Argument(help: "The virtual machine's name or identifier.", completion: CompletionSource.vm)
        var vm: String

        /// The options every subcommand carries.
        @OptionGroup var options: GlobalOptions

        /// The request this command line stands for.
        func verb() throws -> VMCommandRequest.Verb {
            .showInFinder(try SelectorParsing.selector(from: vm, forcingID: options.id))
        }

        /// Selects the VM's bundle in the Finder.
        func run() throws {
            try perform()
        }
    }
}

/// The half a clone and an import share: writing the row a copy answered, and
/// the import's deadline.
enum PreparingCopy {
    /// Writes `row` the way `list` writes one row.
    static func write(_ row: VMSummary, options: GlobalOptions) throws {
        Console.out(
            options.format == .json
                ? try JSONRenderer.render(row)
                : TableRenderer.render([row], quiet: options.quiet))
    }

    /// The row an import answers — the settled one when `waiting` — bounded end
    /// to end by `timeout`.
    ///
    /// One deadline covers the permission answer and the copy together, because
    /// the first is where the wait can be unbounded: a path the sandbox does not
    /// admit puts a permission panel on the Mac's screen, and a script has
    /// nobody there to answer it.
    ///
    /// - Throws: ``CLIFailure`` with ``CLIExitCode/timedOut`` when `timeout`
    ///   runs out first. A copy the app has already started finishes there —
    ///   the deadline bounds this tool's wait, not Kernova's work.
    static func importing(
        _ wirePath: String, waitingForTheCopy waiting: Bool, within timeout: Double?,
        on client: VMCommandClient
    ) throws -> VMSummary {
        let deadline = timeout.map { ImportDeadline(seconds: $0, path: wirePath) }
        let answer = try bounded(by: deadline, on: client) {
            try client.send(.importVM(path: wirePath, waitForOutcome: waiting)).payload()
        }
        guard case .summary(let row) = answer else { throw answer.unexpectedAnswer }
        return row
    }

    /// When an import's `--timeout` runs out, and what it says when it does.
    private struct ImportDeadline {
        let expiresAt: Date
        let expiry: CLIFailure

        init(seconds: Double, path: String) {
            expiresAt = Date(timeIntervalSinceNow: seconds)
            expiry = CLIFailure(
                .timedOut,
                "\u{201C}\(path)\u{201D} was not imported within \(Int(seconds)) seconds.")
        }
    }

    /// Runs `body` with `client`'s read deadline armed to whatever is left of
    /// `deadline`, and the socket's own expiry reworded as what was waited for.
    ///
    /// A deadline already spent never reaches the socket: `SO_RCVTIMEO` reads a
    /// zero interval as no deadline at all.
    private static func bounded<T>(
        by deadline: ImportDeadline?, on client: VMCommandClient, _ body: () throws -> T
    ) throws -> T {
        guard let deadline else { return try body() }
        let remaining = deadline.expiresAt.timeIntervalSinceNow
        guard remaining > 0 else { throw deadline.expiry }
        client.waitForFrames(upTo: remaining)
        do {
            return try body()
        } catch let failure as CLIFailure where failure.code == .timedOut {
            throw deadline.expiry
        }
    }
}
