import Foundation
import KernovaCommandModel
import KernovaLogging

/// What a quit that leaves the app running does to its GUI, which the
/// residency cluster owns.
@MainActor
package protocol QuitHosting: AnyObject {
    /// Closes every user-facing window and settles the headless state.
    func closeGUIForSoftQuit()

    /// Puts the library on screen, without activating the app, for the alert
    /// saying why a quit was called off.
    func surfaceCalledOffQuit()
}

/// The one owner of what a quit does: which senders terminate the agent, the
/// full quit that asks AppKit to, the async save pass that suspends every live
/// guest before the process exits — the first save that fails calling the quit
/// off — and the relaunch a TCC revocation needs.
@MainActor
package final class AppTerminationController {
    private let viewModel: VMLibraryViewModel
    /// Where a quit that leaves the app running changes the GUI.
    private let residency: any QuitHosting

    /// Reads the quit Apple Event being handled — `nil` when the pending quit
    /// was not delivered by one.
    private let pendingQuitEvent: @MainActor () -> QuitEvent?

    /// What the gate learns about a quit Apple Event's sender.
    private let senderProbe: QuitSenderProbe

    /// Asks AppKit to terminate the app.
    private let terminate: @MainActor () -> Void

    /// Answers the reply the termination gate deferred: whether the
    /// termination goes ahead.
    private let replyToTermination: @MainActor (Bool) -> Void

    /// The full quit whose `terminate:` call is on the stack, bound for that
    /// call alone.
    @TaskLocal private static var fullQuit: FullQuit?

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "AppTermination")

    package init(
        viewModel: VMLibraryViewModel, residency: any QuitHosting,
        pendingQuitEvent: @escaping @MainActor () -> QuitEvent?,
        senderProbe: QuitSenderProbe,
        terminate: @escaping @MainActor () -> Void,
        replyToTermination: @escaping @MainActor (Bool) -> Void
    ) {
        self.viewModel = viewModel
        self.residency = residency
        self.pendingQuitEvent = pendingQuitEvent
        self.senderProbe = senderProbe
        self.terminate = terminate
        self.replyToTermination = replyToTermination
    }

    // MARK: - Quit Classification

    /// Bundle identifiers that indicate a TCC-initiated quit.
    private nonisolated static let tccSenderBundleIDs: Set<String> = [
        "com.apple.settings.PrivacySecurity.extension"
    ]

    /// Bundle identifiers whose quit means the whole session is ending.
    ///
    /// `loginwindow` sends each app a `kAEQuitApplication` event as it tears the
    /// session down (logout / restart / shutdown); that quit must terminate the
    /// agent, never be downgraded to a GUI close.
    private nonisolated static let systemQuitSenderBundleIDs: Set<String> = [
        "com.apple.loginwindow"
    ]

    /// Bundle identifiers of user-facing quit affordances that must be treated
    /// like ⌘Q — a soft quit that downgrades to a GUI close, never a real
    /// termination.
    ///
    /// The Dock's "Quit" delivers a `kAEQuitApplication` event from
    /// `com.apple.dock`.
    private nonisolated static let dockSenderBundleIDs: Set<String> = [
        "com.apple.dock"
    ]

    /// What a quit demands of the app — for a quit Apple Event, what
    /// `classifyQuit` assigns to its sender.
    enum QuitClassification: Equatable {
        /// Close the GUI only; the agent stays resident with VMs running headless.
        case stayResident
        /// Terminate the agent and save-suspend running VMs.
        case terminateAndSave
        /// Terminate the agent, save-suspend running VMs, and relaunch after exit:
        /// System Settings quitting the app on a TCC revocation.
        case terminateAndRelaunch
    }

    /// Classifies a quit Apple Event by its sender PID, in isolation from the AE
    /// itself.
    ///
    /// The governing principle: user-facing quit affordances soft-quit;
    /// programmatic and external quits are honored as real quits, and an
    /// unattributable sender fails safe toward termination — saving state
    /// rather than vetoing a possible logout or power-off.
    nonisolated static func classifyQuit(senderPID: pid_t?, sender: QuitSenderProbe) -> QuitClassification {
        // A non-positive PID targets a process group, not a single process, so it
        // can't be probed the same way: unattributable.
        guard let senderPID, senderPID > 0 else { return .terminateAndSave }

        guard sender.isProcessAlive(senderPID) else { return .terminateAndSave }

        if senderPID == getpid() { return .stayResident }

        // Live sender with no resolvable bundle ID (e.g. `osascript` running an
        // AppleScript `quit`) — a programmatic quit; honor it.
        guard let bundleID = sender.bundleID(senderPID) else { return .terminateAndSave }

        if tccSenderBundleIDs.contains(bundleID) { return .terminateAndRelaunch }
        if systemQuitSenderBundleIDs.contains(bundleID) { return .terminateAndSave }
        // The Dock's Quit is a user-facing affordance — soft-quit like ⌘Q.
        if dockSenderBundleIDs.contains(bundleID) { return .stayResident }
        return .terminateAndSave
    }

    /// What the quit the gate is handling demands: what its Apple Event's
    /// sender asks, else a termination when a ``requestFullQuit()`` is what
    /// reached the gate, else a soft quit.
    ///
    /// The event is read first: a quit Apple Event can arrive inside the run
    /// loop the full quit's own `terminate:` call runs.
    ///
    /// While *Continue running in the menu bar* is on (the default), GUI-origin
    /// quits (⌘Q, "Close All Windows", the Dock's Quit) only close the GUI and
    /// leave the app resident with its VMs running headless; off, they terminate
    /// too.
    private func pendingQuitDemand() -> QuitClassification {
        let classification =
            classificationOfQuitEvent() ?? (Self.fullQuit == nil ? .stayResident : .terminateAndSave)
        if classification == .stayResident, !viewModel.preferences.keepInMenuBarOnQuit { return .terminateAndSave }
        return classification
    }

    /// A quit Apple Event, as the gate classifies it.
    package struct QuitEvent: Equatable {
        /// The sender's PID, as the event carries it — `nil` when it names none.
        var senderPID: pid_t?

        package init(senderPID: pid_t? = nil) {
            self.senderPID = senderPID
        }
    }

    /// What the gate can learn about the process that sent a quit Apple Event.
    package struct QuitSenderProbe {
        /// Whether a process with this PID is running.
        let isProcessAlive: (pid_t) -> Bool
        /// The bundle identifier of the application with this PID, or `nil`
        /// when it is no application that has one.
        let bundleID: (pid_t) -> String?

        package init(isProcessAlive: @escaping (pid_t) -> Bool, bundleID: @escaping (pid_t) -> String?) {
            self.isProcessAlive = isProcessAlive
            self.bundleID = bundleID
        }
    }

    /// What the quit Apple Event being handled demands, or `nil` when the
    /// pending quit was not delivered by one: the sender is what decides — see
    /// ``classifyQuit(senderPID:sender:)``.
    ///
    /// Read at the gate, from the event being handled, rather than by a handler
    /// of the controller's own: which handler receives a quit changes with the
    /// process's history. AppKit's own has it until the first scripting Apple
    /// event loads Cocoa Scripting's suite registry, which installs the Standard
    /// Suite's `quit` over any handler registered before it — and under every
    /// one of them the gate is asked inside the event's callout, where the
    /// event is `currentAppleEvent`.
    private func classificationOfQuitEvent() -> QuitClassification? {
        guard let event = pendingQuitEvent() else { return nil }
        return classificationOfQuit(senderPID: event.senderPID)
    }

    /// What a quit delivered by `senderPID` demands, logged.
    private func classificationOfQuit(senderPID: pid_t?) -> QuitClassification {
        // Resolved once and fed to `classifyQuit` as fixed values so the same
        // attribution result also drives the logging below.
        let attributablePID: pid_t? = senderPID.flatMap { pid in
            guard pid > 0, senderProbe.isProcessAlive(pid) else { return nil }
            return pid
        }
        let bundleID = attributablePID.flatMap(senderProbe.bundleID)

        let classification = Self.classifyQuit(
            senderPID: senderPID,
            sender: QuitSenderProbe(
                isProcessAlive: { _ in attributablePID != nil }, bundleID: { _ in bundleID }))

        let record = Self.classificationRecord(
            senderPID: senderPID, attributablePID: attributablePID, bundleID: bundleID,
            classification: classification)
        Self.logger.log(record.level, record.message)
        return classification
    }

    /// The record a quit's classification leaves in the log.
    ///
    /// The classification decides whether running VMs keep running, so an
    /// attributed sender's is a `.notice`, bundle identifier or not — a script's
    /// `osascript` has none. Only an unattributable sender, which fails safe, is
    /// a `.warning`.
    ///
    /// `attributablePID` is `senderPID` when it names a live process, and
    /// `bundleID` that process's, when it has one.
    nonisolated static func classificationRecord(
        senderPID: pid_t?, attributablePID: pid_t?, bundleID: String?, classification: QuitClassification
    ) -> (level: KernovaLogLevel, message: LogMessage) {
        let outcome = String(describing: classification)
        guard let attributablePID else {
            return (
                .warning,
                "Quit Apple Event sender could not be attributed (PID \(senderPID.map(String.init) ?? "none", privacy: .public)) — failing safe to \(outcome, privacy: .public)"
            )
        }
        guard let bundleID else {
            return (
                .notice,
                "Quit Apple Event from PID \(attributablePID, privacy: .public) (no bundle identifier) classified as \(outcome, privacy: .public)"
            )
        }
        return (
            .notice,
            "Quit Apple Event from PID \(attributablePID, privacy: .public) (bundle: \(bundleID, privacy: .public)) classified as \(outcome, privacy: .public)"
        )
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

    /// What a quit comes to, given where the termination is.
    private enum Route {
        /// A soft quit: close the GUI and stay resident.
        case closeGUI
        /// Begin the termination, relaunching after it or not.
        case commit(relaunches: Bool)
        /// The save pass is already running, and decides this quit too.
        case join
        /// The save pass is over: let AppKit end the process.
        case leave
        /// The termination is being called off: AppKit gets nothing.
        case calledOff
    }

    /// The route of the quit being handled, read by both doors it comes
    /// through (``admitsTerminateCall()``, ``handleTerminationRequest()``).
    /// A termination already under way outranks the soft-quit downgrade, since
    /// closing the GUI would tell the user an app that may be about to exit
    /// stays resident.
    private func route() -> Route {
        switch viewModel.library.termination {
        case .leaving(let attempt):
            Self.fullQuit?.callAsFunction(.accepted(attempt.ended))
            return .leave
        case .saving(let attempt):
            // macOS quits and relaunches the app when a TCC permission is
            // revoked, and its built-in relaunch times out while VMs are saving.
            viewModel.joinTermination(relaunches: pendingQuitDemand() == .terminateAndRelaunch)
            Self.logger.log(.notice, "Quit requested while the termination save pass is running — deferring to it")
            Self.fullQuit?.callAsFunction(.accepted(attempt.ended))
            return .join
        case .callingOff(let attempt):
            Self.logger.log(.notice, "Quit requested while the last one is being called off — turning it back")
            Self.fullQuit?.callAsFunction(.accepted(attempt.ended))
            return .calledOff
        case .notBegun:
            let demand = pendingQuitDemand()
            guard demand == .stayResident else { return .commit(relaunches: demand == .terminateAndRelaunch) }
            Self.logger.log(.notice, "GUI-origin quit — closing the GUI; app stays resident")
            // Deferred so the close runs after this termination request is over.
            Task { @MainActor in
                self.residency.closeGUIForSoftQuit()
            }
            return .closeGUI
        }
    }

    /// What `NSApplication.terminate(_:)` asks before AppKit acts: whether
    /// AppKit gets the call.
    ///
    /// As observed on macOS 27.3.1: a menu item, key equivalent or code calls
    /// `terminate:` first, and AppKit asks the gate from inside it, while a
    /// quit Apple Event asks the gate first and calls `terminate:` only to
    /// finish, after `.terminateNow` or the deferred reply. A second
    /// `terminate:` while a reply is deferred ends the process without asking,
    /// so a quit joining the save pass, or arriving while one is called off,
    /// must not reach AppKit; the finishing call, made once every save landed,
    /// must.
    package func admitsTerminateCall() -> Bool {
        switch route() {
        case .commit, .leave: true
        case .closeGUI, .join, .calledOff: false
        }
    }

    /// Answers `applicationShouldTerminate(_:)`.
    ///
    /// A quit an Apple Event asked for is classified here by that event,
    /// whichever handler delivered it — see ``pendingQuitDemand()``.
    ///
    /// A quit that terminates commits here: the library's termination begins,
    /// so admission refuses every operation the save pass did not ask for, and
    /// the pass starts, answering the deferred reply when it ends. A quit
    /// arriving while the pass runs joins it.
    package func handleTerminationRequest() -> TerminationReply {
        switch route() {
        case .closeGUI, .calledOff:
            return .cancel
        case .join:
            // Deferred, never cancelled: a `.cancel` here would report a veto to
            // whoever asked, and loginwindow reads that as the app refusing a
            // logout, restart, or shut down.
            return .later
        case .leave:
            return .now
        case .commit(let relaunches):
            let attempt = viewModel.beginTermination(relaunches: relaunches)
            // Answered before the pass's task exists, so a quit verb's caller
            // holds the attempt's outcome ahead of anything the pass does.
            Self.fullQuit?.callAsFunction(.accepted(attempt.ended))
            Task { @MainActor in
                if let (instance, error) = await self.runTerminationSavePass() {
                    self.callOffTermination(failedToSave: instance, error: error)
                } else {
                    // Only a quit that can no longer be called off abandons
                    // work: the arrivals still writing, and the drags a guest
                    // still running holds, whose staged trees would otherwise
                    // wait for the next launch's reclaim and whose promises
                    // would be resolved on the way out.
                    self.viewModel.abandonWorkForTermination()
                    self.viewModel.finishTerminationSaves()
                    self.replyToTermination(true)
                }
            }
            return .later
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
        viewModel.callOffTermination(failure)
        // Settled once AppKit's wait has unwound — see
        // ``VMLibrary/Termination/callingOff(_:)``.
        RunLoop.main.perform(inModes: [.default]) { [viewModel] in
            MainActor.assumeIsolated { viewModel.settleCalledOffTermination() }
        }
        replyToTermination(false)
        residency.surfaceCalledOffQuit()
        viewModel.present(failure, failing: .quit, about: .vm(instance))
    }

    /// Answers `applicationWillTerminate(_:)`.
    package func handleWillTerminate() {
        if case .leaving(let attempt) = viewModel.library.termination, attempt.relaunches {
            launchRelaunchHelper()
        }
    }

    // MARK: - Full Quit

    /// What AppKit made of a full quit.
    package enum FullQuitAnswer: Equatable, Sendable {
        /// The quit reached a termination, whose outcome says whether
        /// every VM was saved: success, and the process ends; a failure, and
        /// the quit was called off.
        case accepted(VMOutcome)
        /// AppKit turned the quit away without asking the app; nothing changed.
        case refused
    }

    /// One full quit's answer, given once: `accepted` from the gate, which is
    /// asked while `terminate:` is still on the stack, else `refused` once that
    /// returns.
    @MainActor
    private final class FullQuit {
        private var answer: ((FullQuitAnswer) -> Void)?

        init(answer: @escaping (FullQuitAnswer) -> Void) {
            self.answer = answer
        }

        func callAsFunction(_ result: FullQuitAnswer) {
            answer?(result)
            answer = nil
        }
    }

    /// The "truly terminate the resident app" path someone asked for: asks
    /// AppKit to terminate, bypassing the keep-in-menu-bar downgrade, and
    /// answers once AppKit has taken the quit or turned it away. A command
    /// verb, an intent and a menu action all come this way.
    ///
    /// An accepted quit answers before anything is saved. One asked for while a
    /// termination is already under way gets that termination's outcome.
    @discardableResult
    package func requestFullQuit() async -> FullQuitAnswer {
        Self.logger.log(.notice, "User-requested full quit")
        let answer: FullQuitAnswer = await withCheckedContinuation { continuation in
            callTerminate(for: FullQuit { continuation.resume(returning: $0) })
        }
        if answer == .refused { Self.logRefusedQuit() }
        return answer
    }

    /// The full quit a state of the app asks for, not a person: the last
    /// window closing with *Continue running in the menu bar* off.
    ///
    /// `isDue` is read in the job that calls `terminate:`, so a request that
    /// waited its turn is dropped once that state has gone — as it has when a
    /// quit was called off meanwhile and the library is back up for its alert.
    package func requestQuit(while isDue: @escaping @MainActor () -> Bool) {
        let quit = FullQuit { answer in
            if answer == .refused { Self.logRefusedQuit() }
        }
        callTerminate(for: quit, while: isDue)
    }

    /// Calls `terminate:` for `quit` while `isDue` holds, answering `.refused`
    /// when the gate was never asked.
    private func callTerminate(for quit: FullQuit, while isDue: @escaping @MainActor () -> Bool = { true }) {
        // A run-loop block, never a main-actor job: `terminate:` runs the
        // run loop until a deferred reply comes (Apple's `terminate(_:)`
        // documentation), and a run loop nested inside a main-queue job
        // drains no other main-queue job, the save pass's among them.
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated {
                guard isDue() else {
                    Self.logger.log(.notice, "A quit asked for by the app's state is no longer due — dropped")
                    return
                }
                Self.$fullQuit.withValue(quit) { self.terminate() }
                quit(.refused)
            }
        }
    }

    private static func logRefusedQuit() {
        logger.log(.error, "macOS refused the quit without asking Kernova; nothing changed")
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
