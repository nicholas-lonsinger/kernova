import Foundation
import KernovaCommandModel
import KernovaLogging

/// What a quit asks of the residency cluster, which owns the app's GUI.
@MainActor
package protocol QuitHosting: AnyObject {
    /// Whether the app has no window on screen and is set to quit for it.
    var isWindowlessAndSetToQuit: Bool { get }

    /// Closes every user-facing window and settles the headless state.
    func closeGUIForSoftQuit()

    /// Puts the library on screen, without activating the app, for the alert
    /// saying why a quit was called off.
    func surfaceCalledOffQuit()
}

/// The one owner of what a quit does: which quits end the app, the call that
/// asks AppKit to terminate, the gate AppKit asks, the async save pass that
/// suspends every live guest before the process exits — the first save that
/// fails calling the quit off — and the relaunch a TCC revocation needs.
@MainActor
package final class AppTerminationController {
    private let viewModel: VMLibraryViewModel
    /// Where a quit reads and changes the GUI.
    private let residency: any QuitHosting

    /// Reads the quit Apple Event being handled — `nil` when the pending quit
    /// was not delivered by one.
    ///
    /// Read at the gate, from the event being handled, rather than by a handler
    /// of the controller's own: which handler receives a quit changes once
    /// Cocoa Scripting loads its suite registry, and under each of them the
    /// gate is asked while the event is `currentAppleEvent`.
    private let pendingQuitEvent: @MainActor () -> QuitEvent?

    /// Asks AppKit to terminate the app.
    private let terminate: @MainActor () -> Void

    /// Answers the reply the termination gate deferred: whether the
    /// termination goes ahead.
    private let replyToTermination: @MainActor (Bool) -> Void

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "AppTermination")

    package init(
        viewModel: VMLibraryViewModel, residency: any QuitHosting,
        pendingQuitEvent: @escaping @MainActor () -> QuitEvent?,
        terminate: @escaping @MainActor () -> Void,
        replyToTermination: @escaping @MainActor (Bool) -> Void
    ) {
        self.viewModel = viewModel
        self.residency = residency
        self.pendingQuitEvent = pendingQuitEvent
        self.terminate = terminate
        self.replyToTermination = replyToTermination
    }

    // MARK: - Quits

    /// A quit Apple Event, as the gate reads it.
    package struct QuitEvent: Equatable {
        /// The sender's PID, as the event carries it — `nil` when it names none.
        var senderPID: pid_t?
        /// The sender's bundle identifier, or `nil` when it is no running
        /// application that has one.
        var senderBundleID: String?

        package init(senderPID: pid_t? = nil, senderBundleID: String? = nil) {
            self.senderPID = senderPID
            self.senderBundleID = senderBundleID
        }
    }

    /// What `event` asks of the app, by its sender.
    private static func request(of event: QuitEvent) -> QuitRequest {
        let request: QuitRequest =
            switch event.senderBundleID {
            case "com.apple.dock": .quitCommand
            case "com.apple.settings.PrivacySecurity.extension": .privacyChange
            // Among others: loginwindow's logout, restart and shutdown, and an
            // `osascript`.
            default: .fullQuit
            }
        logger.log(
            .notice,
            "Quit Apple Event from PID \(event.senderPID.map(String.init) ?? "none", privacy: .public) (bundle: \(event.senderBundleID ?? "none", privacy: .public)) taken as \(String(describing: request), privacy: .public)"
        )
        return request
    }

    /// Whether `request` ends the process, rather than only closing the GUI.
    private func endsTheApp(_ request: QuitRequest) -> Bool {
        request != .quitCommand || !viewModel.preferences.keepInMenuBarOnQuit
    }

    /// Takes a quit asked for inside the app: closes the GUI, or has AppKit
    /// asked to terminate.
    package func quit(_ request: QuitRequest) {
        if endsTheApp(request) {
            attempt(for: request)
        } else if case .notBegun = viewModel.library.termination {
            closeGUI()
        }
    }

    /// The full quit a command verb or an intent asks for, answering once it is
    /// taken — before anything is saved — with the outcome that says whether
    /// every VM was saved. One asked for while a termination is under way gets
    /// that termination's outcome.
    ///
    /// - Throws: ``CommandError/quitRefused`` when AppKit turns the quit away.
    package func fullQuit() async throws -> VMOutcome {
        let attempt = attempt(for: .fullQuit)
        try await attempt.taken.value()
        return attempt.ended
    }

    /// The termination a quit that ends the app is part of: the one under way,
    /// or one asked for now.
    @discardableResult
    private func attempt(for request: QuitRequest) -> VMLibrary.TerminationAttempt {
        switch viewModel.library.termination {
        case .notBegun:
            return ask(for: request)
        case .asking(let attempt, _):
            viewModel.library.strengthenTerminationAsk(to: request)
            return attempt
        case .saving(let attempt, _), .leaving(let attempt, _):
            return attempt
        }
    }

    /// Has AppKit asked to terminate once the run loop is back in its default
    /// mode.
    ///
    /// A run-loop block, never a main-actor job: `terminate:` runs the run loop
    /// until a deferred reply comes, and a run loop nested inside a main-queue
    /// job drains no other main-queue job, the save pass's among them.
    ///
    /// Apple documents that the deferred reply's wait runs the run loop in
    /// `NSModalPanelRunLoopMode` (`NSApplication.terminate(_:)`,
    /// `NSApplication.TerminateReply.terminateLater`), so a default-mode block
    /// cannot run inside that wait, whichever quit started it. As observed on
    /// macOS 27.3.1, and not documented, a `terminate:` made inside the wait
    /// ends the process without asking the delegate.
    private func ask(for request: QuitRequest) -> VMLibrary.TerminationAttempt {
        if request == .lastWindowClosed {
            Self.logger.log(.notice, "Last window closed with the app set to quit — terminating")
        }
        let attempt = viewModel.library.askForTermination(for: request)
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated { self.callTerminate(for: attempt) }
        }
        return attempt
    }

    /// Asks AppKit to terminate, if `attempt` still waits to.
    private func callTerminate(for attempt: VMLibrary.TerminationAttempt) {
        guard case .asking(let pending, let request) = viewModel.library.termination, pending == attempt else {
            return
        }
        if request == .lastWindowClosed, !residency.isWindowlessAndSetToQuit {
            Self.logger.log(.notice, "A quit asked for by the app's state is no longer due — dropped")
            viewModel.library.dropTerminationAsk(CommandError.quitRefused)
            return
        }
        Self.logger.log(.notice, "Asking AppKit to terminate, for \(String(describing: request), privacy: .public)")
        terminate()
        if case .asking(let pending, _) = viewModel.library.termination, pending == attempt {
            Self.logger.log(.error, "macOS refused the quit without asking Kernova; nothing changed")
            viewModel.library.dropTerminationAsk(CommandError.quitRefused)
        }
    }

    /// Closes the GUI and leaves the app running, after the call asking for it.
    private func closeGUI() {
        Self.logger.log(.notice, "GUI-origin quit — closing the GUI; app stays resident")
        Task { @MainActor in
            self.residency.closeGUIForSoftQuit()
        }
    }

    // MARK: - Termination Gate

    /// The gate's answer to `applicationShouldTerminate(_:)`.
    package enum TerminationReply: Equatable {
        /// The quit does not happen.
        case cancel
        /// Terminate at once.
        case now
        /// Terminate once the save pass answers.
        case later
    }

    /// Whether the save pass is over and AppKit may end the process.
    package var isLeaving: Bool {
        if case .leaving = viewModel.library.termination { true } else { false }
    }

    /// Answers `applicationShouldTerminate(_:)`.
    ///
    /// A quit that terminates commits here: the library's termination begins,
    /// so admission refuses every operation the save pass did not ask for, and
    /// the pass starts, answering the deferred reply when it ends. A quit
    /// arriving while the pass runs is deferred to it, never cancelled: a
    /// `.cancel` reports a veto to whoever asked, and loginwindow reads that as
    /// the app refusing a logout, restart, or shut down.
    package func handleTerminationRequest() -> TerminationReply {
        let eventRequest = pendingQuitEvent().map(Self.request(of:))
        // macOS quits and relaunches the app when a TCC permission is revoked,
        // and its built-in relaunch times out while VMs are saving.
        let relaunches = eventRequest == .privacyChange
        let reply: TerminationReply
        switch viewModel.library.termination {
        case .notBegun:
            if endsTheApp(eventRequest ?? .fullQuit) {
                beginTermination(relaunches: relaunches)
                reply = .later
            } else {
                closeGUI()
                reply = .cancel
            }
        case .asking:
            beginTermination(relaunches: relaunches)
            reply = .later
        case .saving:
            if relaunches { viewModel.library.relaunchAfterTermination() }
            reply = .later
        case .leaving:
            reply = .now
        }
        Self.logger.log(.notice, "AppKit asked whether to terminate: \(String(describing: reply), privacy: .public)")
        return reply
    }

    /// Commits the termination and starts its save pass.
    private func beginTermination(relaunches: Bool) {
        // Taken before the pass's task exists, so a quit verb's caller holds
        // the attempt's outcome ahead of anything the pass does.
        viewModel.library.commitTermination(relaunches: relaunches)
        Task { @MainActor in
            if let (instance, error) = await self.runTerminationSavePass() {
                self.callOffTermination(failedToSave: instance, error: error)
            } else {
                // Only a quit that can no longer be called off abandons work:
                // the arrivals still writing, and the drags a guest still
                // running holds, whose staged trees would otherwise wait for
                // the next launch's reclaim and whose promises would be
                // resolved on the way out.
                self.viewModel.abandonWorkForTermination()
                self.viewModel.library.finishTerminationSaves()
                self.replyToTermination(true)
            }
        }
    }

    /// Keeps Kernova running after `instance` could not be saved, and tells
    /// the user why.
    private func callOffTermination(failedToSave instance: VMInstance, error: any Error) {
        let failure = CommandError.operationFailed(
            verb: .quit,
            message:
                "\u{201C}\(instance.name)\u{201D} couldn\u{2019}t be suspended, so Kernova is still running. "
                + error.localizedDescription,
            offering: viewModel.steps(offeredBy: error))
        viewModel.library.callOffTermination(failure)
        replyToTermination(false)
        residency.surfaceCalledOffQuit()
        viewModel.present(failure, failing: .quit, about: .vm(instance))
    }

    /// Answers `applicationWillTerminate(_:)`.
    package func handleWillTerminate() {
        if case .leaving(_, relaunches: true) = viewModel.library.termination {
            launchRelaunchHelper()
        }
    }

    // MARK: - Save Pass

    /// Save-suspends every VM a quit saves, one session at a time, and waits
    /// out whatever a quit must not exit through whenever nothing is left to
    /// save. With neither, it ends at once; the first save that fails ends it
    /// too.
    ///
    /// Saving comes first, so an operation that never ends holds back only
    /// the process's exit, never another VM's save. The wait ends as soon as
    /// another VM settles live, and more work a quit waits out can follow:
    /// an Ephemeral VM's power-off admits its baseline revert, and an
    /// operation's end admits the reconcile an edit admitted before the quit
    /// owes that VM. Nothing else can: the library's termination has begun, so
    /// admission refuses every other operation — which is also why a VM
    /// selected here is still settled live when its save is decided, in the
    /// same main-actor turn.
    ///
    /// - Returns: The VM whose save failed and how, or `nil` when every one
    ///   was saved.
    private func runTerminationSavePass() async -> (VMInstance, any Error)? {
        var savedCount = 0
        while true {
            if let instance = nextVMToSave() {
                do {
                    try await viewModel.saveForTermination(instance)
                    savedCount += 1
                } catch {
                    Self.logger.log(
                        .error,
                        "Failed to save '\(instance.name, privacy: .public)' during termination, calling the quit off: \(error.localizedDescription, privacy: .public)"
                    )
                    return (instance, error)
                }
                continue
            }
            guard viewModel.quitMustWaitOut else { break }
            Self.logger.log(.notice, "Termination waiting on work a quit must not exit through")
            await waitForObservedChange { [viewModel] in
                !viewModel.quitMustWaitOut || self.nextVMToSave() != nil
            }
        }
        Self.logger.log(.notice, "Termination save complete: \(savedCount, privacy: .public) saved")
        return nil
    }

    /// The first VM whose session a quit save-suspends
    /// (``VMLifecycle/QuitStanding/savesSession(_:)``).
    private func nextVMToSave() -> VMInstance? {
        viewModel.instances.first {
            if case .savesSession = $0.lifecycle.quit { true } else { false }
        }
    }

    // MARK: - Relaunch

    /// Launches the relaunch helper, which monitors this process and re-opens the
    /// app after it terminates.
    ///
    /// Used for TCC revocations, where the built-in relaunch times out during VM save.
    private func launchRelaunchHelper() {
        let products = viewModel.library.bundleProducts
        guard let helperURL = products.relaunchHelperURL else {
            Self.logger.log(.fault, "Relaunch helper not found in app bundle")
            assertionFailure("Relaunch helper not found in app bundle")
            return
        }

        let pid = ProcessInfo.processInfo.processIdentifier
        let bundlePath = products.bundleURL.path

        do {
            let process = Process()
            process.executableURL = helperURL
            process.arguments = [String(pid), bundlePath]
            try process.run()
            Self.logger.log(.notice, "Launched relaunch helper (watching PID \(pid, privacy: .public))")
        } catch {
            Self.logger.log(
                .error, "Failed to launch relaunch helper: \(error.localizedDescription, privacy: .public)"
            )
        }
    }
}
