import Foundation
import KernovaLogging

/// The GUI close a downgraded quit needs, which the residency cluster owns.
@MainActor
package protocol SoftQuitHosting: AnyObject {
    /// Closes every user-facing window and settles the headless state.
    func closeGUIForSoftQuit()
}

/// The one owner of what a quit does: which senders terminate the agent, the
/// full quit that asks AppKit to, the async save pass that suspends every live
/// guest before the process exits, and the relaunch a TCC revocation needs.
@MainActor
package final class AppTerminationController {
    private let viewModel: VMLibraryViewModel
    /// Where a downgraded quit closes the GUI.
    private let residency: any SoftQuitHosting

    /// Whether `applicationWillTerminate` launches the relaunch helper: a TCC
    /// revocation's quit that had to wait on the save pass, whose length
    /// outlasts macOS's own relaunch.
    private var relaunchAfterTermination = false

    /// Reads the quit Apple Event being handled — `nil` when the pending quit
    /// was not delivered by one.
    private let pendingQuitEvent: @MainActor () -> QuitEvent?

    /// What the gate learns about a quit Apple Event's sender.
    private let senderProbe: QuitSenderProbe

    /// Asks AppKit to terminate the app.
    private let terminate: @MainActor () -> Void

    /// Answers the reply the termination gate deferred, letting the termination
    /// go ahead.
    private let replyToTermination: @MainActor () -> Void

    /// The full quit whose `terminate:` call is on the stack, bound for that
    /// call alone.
    @TaskLocal private static var fullQuit: FullQuit?

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "AppTermination")

    package init(
        viewModel: VMLibraryViewModel, residency: any SoftQuitHosting,
        pendingQuitEvent: @escaping @MainActor () -> QuitEvent?,
        senderProbe: QuitSenderProbe,
        terminate: @escaping @MainActor () -> Void,
        replyToTermination: @escaping @MainActor () -> Void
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
        /// Begin the termination.
        case commit
        /// The save pass is already running, and ends the process for this
        /// quit too.
        case join
        /// The save pass is over: let AppKit end the process.
        case leave
    }

    /// The route of the quit being handled, read by both doors it comes
    /// through (``admitsTerminateCall()``, ``handleTerminationRequest()``).
    /// A termination already under way outranks the soft-quit downgrade, since
    /// closing the GUI would tell the user an app on its way out stays
    /// resident.
    private func route() -> Route {
        if viewModel.library.termination == .leaving {
            Self.fullQuit?.callAsFunction(.accepted)
            return .leave
        }
        let demand = pendingQuitDemand()
        // macOS quits and relaunches the app when a TCC permission is revoked, and
        // its built-in relaunch times out while VMs are saving. Mark for relaunch
        // so `applicationWillTerminate` launches the helper after saves complete.
        if demand == .terminateAndRelaunch {
            relaunchAfterTermination = true
        }
        if viewModel.library.termination == .saving {
            Self.logger.log(.notice, "Quit requested while the termination save pass is running — deferring to it")
            Self.fullQuit?.callAsFunction(.accepted)
            return .join
        }
        guard demand == .stayResident else { return .commit }
        Self.logger.log(.notice, "GUI-origin quit — closing the GUI; app stays resident")
        // Deferred so the close runs after this termination request is over.
        Task { @MainActor in
            self.residency.closeGUIForSoftQuit()
        }
        return .closeGUI
    }

    /// What `NSApplication.terminate(_:)` asks before AppKit acts: whether
    /// AppKit gets the call.
    ///
    /// As observed on macOS 27.3.1: a menu item, key equivalent or code calls
    /// `terminate:` first, and AppKit asks the gate from inside it, while a
    /// quit Apple Event asks the gate first and calls `terminate:` only to
    /// finish, after `.terminateNow` or the deferred reply. A second
    /// `terminate:` while a reply is deferred ends the process without asking,
    /// so a quit joining the save pass must not reach AppKit; the finishing
    /// call, made once the pass is over, must.
    package func admitsTerminateCall() -> Bool {
        switch route() {
        case .commit, .leave: true
        case .closeGUI, .join: false
        }
    }

    /// Answers `applicationShouldTerminate(_:)`.
    ///
    /// A quit an Apple Event asked for is classified here by that event,
    /// whichever handler delivered it — see ``pendingQuitDemand()``.
    ///
    /// A quit that terminates commits here: the library's termination begins,
    /// so admission refuses every operation the save pass did not ask for, and
    /// the pass starts, answering the deferred reply when it ends. It runs
    /// once; a later quit joins it.
    package func handleTerminationRequest() -> TerminationReply {
        switch route() {
        case .closeGUI:
            return .cancel
        case .join:
            // Deferred, never cancelled: a `.cancel` here would report a veto to
            // whoever asked, and loginwindow reads that as the app refusing a
            // logout, restart, or shut down.
            return .later
        case .leave:
            return .now
        case .commit:
            viewModel.beginTermination()
            viewModel.abandonWorkForTermination()
            // Answered before the pass's task exists, so a quit verb's answer is
            // on its way to its caller ahead of anything the pass does.
            Self.fullQuit?.callAsFunction(.accepted)
            Task { @MainActor in
                await self.runTerminationSavePass()
                // A drop/odoc delivered during the async save window above can
                // register a fresh arrival, and a guest still running can begin
                // a drag out, so sweep again before leaving: a staged tree would
                // wait for the next launch's reclaim, and a drag's promises
                // would be resolved on the way out.
                self.viewModel.abandonWorkForTermination()
                self.viewModel.finishTerminationSaves()
                self.replyToTermination()
            }
            return .later
        }
    }

    /// Answers `applicationWillTerminate(_:)`.
    package func handleWillTerminate() {
        if relaunchAfterTermination {
            launchRelaunchHelper()
        }
    }

    // MARK: - Full Quit

    /// What AppKit made of a full quit.
    package enum FullQuitAnswer: Equatable, Sendable {
        /// The termination has begun, and ends the process.
        case accepted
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

    /// The single "truly terminate the resident app" path: asks AppKit to
    /// terminate, bypassing the keep-in-menu-bar downgrade, and answers once
    /// AppKit has taken the quit or turned it away. A command verb, an intent,
    /// an observation-driven reconcile and a menu action all come this way.
    ///
    /// An accepted quit answers before anything is saved. One asked for while a
    /// termination is already under way joins it.
    @discardableResult
    package func requestFullQuit() async -> FullQuitAnswer {
        Self.logger.log(.notice, "User-requested full quit")
        let answer: FullQuitAnswer = await withCheckedContinuation { continuation in
            let quit = FullQuit { continuation.resume(returning: $0) }
            // A run-loop block, never a main-actor job: `terminate:` runs the
            // run loop until a deferred reply comes (Apple's `terminate(_:)`
            // documentation), and a run loop nested inside a main-queue job
            // drains no other main-queue job, the save pass's among them.
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    Self.$fullQuit.withValue(quit) { self.terminate() }
                    quit(.refused)
                }
            }
        }
        if answer == .refused {
            Self.logger.log(.error, "macOS refused the quit without asking Kernova; nothing changed")
        }
        return answer
    }

    // MARK: - Save Pass

    /// Save-suspends every VM a quit saves, one session at a time, and waits
    /// out whatever a quit must not exit through whenever nothing is left to
    /// save. With neither, it ends at once.
    ///
    /// Saving comes first, so an operation that never ends holds back only
    /// the process's exit, never another VM's save. The wait ends as soon as
    /// another VM settles live, and more work a quit waits out can follow:
    /// an Ephemeral VM's power-off — a save's force-stop fallback among them —
    /// admits its baseline revert, and an operation's end admits the reconcile
    /// an edit admitted before the quit owes that VM. Nothing else can: the
    /// library's termination has begun, so admission refuses every other
    /// operation — which is also why a VM selected here is still settled live
    /// when its save is decided, in the same main-actor turn.
    ///
    /// Each session is saved at most once: a force stop that failed leaves the
    /// same session live, and re-selecting it would loop forever, while a VM
    /// brought back live by a revert holds a new session and is saved again.
    private func runTerminationSavePass() async {
        var handled: Set<UUID> = []
        var savedCount = 0
        var failedCount = 0
        while true {
            if let (instance, sessionID) = nextSessionToSave(excluding: handled) {
                handled.insert(sessionID)
                if await saveForTermination(instance) {
                    savedCount += 1
                } else {
                    failedCount += 1
                }
                continue
            }
            guard viewModel.quitMustWaitOut else { break }
            Self.logger.log(.notice, "Termination waiting on work a quit must not exit through")
            let saved = handled
            await waitForObservedChange { [viewModel] in
                !viewModel.quitMustWaitOut || self.nextSessionToSave(excluding: saved) != nil
            }
        }
        Self.logger.log(
            .notice,
            "Termination save complete: \(savedCount, privacy: .public) saved, \(failedCount, privacy: .public) failed"
        )
    }

    /// The first VM a quit save-suspends on a session not in `handled`, and
    /// that session.
    private func nextSessionToSave(excluding handled: Set<UUID>) -> (VMInstance, UUID)? {
        for instance in viewModel.instances {
            guard let sessionID = Self.sessionToSave(of: instance), !handled.contains(sessionID)
            else { continue }
            return (instance, sessionID)
        }
        return nil
    }

    /// The session a quit save-suspends of `instance`
    /// (``VMLifecycle/QuitStanding/savesSession(_:)``), or `nil`.
    private static func sessionToSave(of instance: VMInstance) -> UUID? {
        guard case .savesSession(let sessionID) = instance.lifecycle.quit else { return nil }
        return sessionID
    }

    /// Save-suspends one VM for termination, force-stopping it when the save
    /// fails and left a guest still live, so a half-live VM can't outlive the
    /// process.
    ///
    /// A save that failed on its own terms ended its session on the way out,
    /// which is why the termination is asked for only where a Force Stop is
    /// still admitted: the VM it is owed to is one handed back live.
    ///
    /// - Returns: `true` when the state was saved.
    private func saveForTermination(_ instance: VMInstance) async -> Bool {
        do {
            try await viewModel.saveForTermination(instance)
            return true
        } catch {
            Self.logger.log(
                .error,
                "Failed to save '\(instance.name, privacy: .public)' during termination: \(error.localizedDescription, privacy: .public)"
            )
            guard instance.activity.decide(.sessionAction(.forceStop), posture: .commit) == .admit
            else { return false }
            do {
                try await viewModel.tryForceStop(instance)
            } catch {
                Self.logger.log(
                    .error,
                    "Failed to force-stop '\(instance.name, privacy: .public)' during termination: \(error.localizedDescription, privacy: .public)"
                )
            }
            return false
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
