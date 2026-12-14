import Foundation
import KernovaLogging

/// The GUI close a downgraded quit needs, which the residency cluster owns.
@MainActor
package protocol SoftQuitHosting: AnyObject {
    /// Closes every user-facing window and settles the headless state.
    func closeGUIForSoftQuit()
}

/// The one owner of what a quit does: which senders terminate the agent, the
/// async save pass that suspends every live guest before the process exits, and
/// the relaunch a TCC revocation needs.
@MainActor
package final class AppTerminationController {
    private let viewModel: VMLibraryViewModel
    /// Where a downgraded quit closes the GUI.
    private let residency: any SoftQuitHosting

    /// Where the termination save pass is. It runs at most once — a second
    /// pass's save would be refused as busy on the VM the first is saving, and
    /// the catch would force-stop it mid-save — so every later quit joins it,
    /// and it always ends by ending the termination.
    private var savePass: SavePass = .notStarted

    /// Whether `applicationWillTerminate` launches the relaunch helper: a TCC
    /// revocation's quit that had to wait on the save pass, whose length
    /// outlasts macOS's own relaunch.
    private var relaunchAfterTermination = false

    /// Reads the quit Apple Event being handled — `nil` when the pending quit
    /// was not delivered by one.
    private let pendingQuitEvent: @MainActor () -> QuitEvent?

    /// What the gate learns about a quit Apple Event's sender.
    private let senderProbe: QuitSenderProbe

    /// Ends the termination a finished save pass ran for.
    private let endTermination: @MainActor (TerminationEnding) -> Void

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "AppTermination")

    package init(
        viewModel: VMLibraryViewModel, residency: any SoftQuitHosting,
        pendingQuitEvent: @escaping @MainActor () -> QuitEvent?,
        senderProbe: QuitSenderProbe,
        endTermination: @escaping @MainActor (TerminationEnding) -> Void
    ) {
        self.viewModel = viewModel
        self.residency = residency
        self.pendingQuitEvent = pendingQuitEvent
        self.senderProbe = senderProbe
        self.endTermination = endTermination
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

    /// What the quit the gate is handling demands.
    ///
    /// While *Continue running in the menu bar* is on (the default), GUI-origin
    /// quits (⌘Q, "Close All Windows", the Dock's Quit) only close the GUI and
    /// leave the app resident with its VMs running headless. The true-quit
    /// affordances need no demand: ``requestFullQuit()`` starts the save pass,
    /// which outranks it.
    private func pendingQuitDemand() -> QuitClassification {
        let classification = classificationOfQuitEvent() ?? .stayResident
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
    /// Suite's `quit` over any handler registered before it — and every one of
    /// them calls `terminate:` inside the event's callout, where the event is
    /// `currentAppleEvent`.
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

    /// Where the termination save pass is.
    enum SavePass: Equatable {
        case notStarted
        /// Saving; `owesDeferredReply` when the gate has answered `.later` and
        /// AppKit is waiting on the reply the finished pass owes it.
        case running(owesDeferredReply: Bool)
        /// Finished, and the termination it ran for is being ended.
        case completed
    }

    /// What the termination gate does with a quit request.
    enum TerminationOutcome: Equatable {
        /// Downgrade the quit to a GUI close; the app stays resident.
        case closeGUI
        /// Wait on the save pass already running, without starting a second one.
        case deferToSavePass
        /// Nothing to save and nothing to wait out.
        case terminateNow
        /// Reply later: wait out whatever a quit must not exit through, then
        /// save-suspend whatever is still live.
        case saveThenTerminate
    }

    /// The gate's answer to `applicationShouldTerminate(_:)`.
    package enum TerminationReply: Equatable {
        /// The quit does not happen.
        case cancel
        /// Terminate at once.
        case now
        /// Terminate once the save pass answers.
        case later
    }

    /// Decides the termination gate's reply to a quit demanding `demand`.
    ///
    /// `quitMustWaitOut` forces the deferred reply even when the gate has
    /// nothing of its own to save — ``VMLibrary/quitMustWaitOut``. The window
    /// reconcile answers a different question with `hasUninterruptibleWork`: it
    /// may defer a quit nobody asked for indefinitely, where an explicit quit
    /// may only wait out what termination would corrupt.
    ///
    /// A running save pass outranks the soft-quit downgrade: the app is already
    /// on its way out, so closing the GUI and telling the user it stays resident
    /// would be false.
    ///
    /// A *completed* pass outranks everything: it is the app's own two-phase
    /// quit asking to leave, with the saving already done, and the gate has only
    /// to get out of the way.
    nonisolated static func terminationOutcome(
        savePass: SavePass,
        demand: QuitClassification,
        quitMustWaitOut: Bool,
        hasInstancesToSave: Bool
    ) -> TerminationOutcome {
        switch savePass {
        case .completed:
            return .terminateNow
        case .running:
            return .deferToSavePass
        case .notStarted:
            guard demand != .stayResident else { return .closeGUI }
            return quitMustWaitOut || hasInstancesToSave ? .saveThenTerminate : .terminateNow
        }
    }

    /// Answers `applicationShouldTerminate(_:)`.
    ///
    /// Every quit path funnels through `terminate:` and thus this method, so
    /// this single gate covers them all — see ``pendingQuitDemand()``. A quit
    /// an Apple Event asked for is classified here by that event, whichever
    /// handler delivered it.
    ///
    /// `.later` is reached only by a termination AppKit begins on its own, and
    /// is answered by the save pass — see ``requestFullQuit()``.
    package func handleTerminationRequest() -> TerminationReply {
        let demand = pendingQuitDemand()
        switch Self.terminationOutcome(
            savePass: savePass,
            demand: demand,
            quitMustWaitOut: viewModel.quitMustWaitOut,
            hasInstancesToSave: viewModel.instances.contains { Self.sessionToSave(of: $0) != nil }
        ) {
        case .closeGUI:
            Self.logger.log(.notice, "GUI-origin quit — closing the GUI; app stays resident")
            // Defer so the close runs after this termination request is fully
            // cancelled.
            Task { @MainActor in
                self.residency.closeGUIForSoftQuit()
            }
            return .cancel

        case .deferToSavePass:
            // Deferred, never cancelled: a `.cancel` here would report a veto to
            // whoever asked, and loginwindow reads that as the app refusing a
            // logout, restart, or shut down. `.later` runs a
            // nested wait instead, and the reply this records is what the
            // running pass answers it with when it finishes.
            if demand == .terminateAndRelaunch {
                relaunchAfterTermination = true
            }
            savePass = .running(owesDeferredReply: true)
            Self.logger.log(.notice, "Quit requested while the termination save pass is running — deferring to it")
            return .later

        case .terminateNow:
            viewModel.abandonWorkForTermination()
            return .now

        case .saveThenTerminate:
            // macOS quits and relaunches the app when a TCC permission is revoked, and
            // its built-in relaunch times out while VMs are saving. Mark for relaunch
            // so `applicationWillTerminate` launches the helper after saves complete.
            if demand == .terminateAndRelaunch {
                relaunchAfterTermination = true
            }
            runSavePassThenEndTermination(owesDeferredReply: true)
            return .later
        }
    }

    /// Answers `applicationWillTerminate(_:)`.
    package func handleWillTerminate() {
        if relaunchAfterTermination {
            launchRelaunchHelper()
        }
    }

    /// The single "truly terminate the resident app" path: save every live
    /// guest, then ask AppKit to terminate.
    ///
    /// Two phases, in that order, because the one-phase form cannot work from
    /// here. Terminating first makes the gate reply `.later`, and
    /// AppKit answers that by spinning a nested run loop — which the save pass
    /// this controller runs cannot make progress inside, since it is a
    /// main-actor `Task` and the caller may already be occupying the main queue.
    /// Saving first leaves the gate nothing to wait for, so the caller's context
    /// stops mattering: a command verb, an intent, an observation-driven
    /// reconcile and a menu action all reach this the same way.
    ///
    /// A termination AppKit begins itself — a quit Apple Event, a logout, a TCC
    /// revocation — arrives from its event loop, where that nested wait is safe,
    /// so ``handleTerminationRequest()`` keeps the deferred reply for those and
    /// the pass answers it on the way out.
    ///
    /// A second request while the pass runs joins it rather than starting
    /// another: the pass always ends by ending the termination.
    package func requestFullQuit() {
        guard savePass == .notStarted else {
            Self.logger.log(.notice, "Full quit requested again — joining the save pass already running")
            return
        }
        Self.logger.log(.notice, "User-requested full quit — saving live guests, then terminating")
        runSavePassThenEndTermination(owesDeferredReply: false)
    }

    /// How a finished save pass ends the termination it ran for.
    package enum TerminationEnding: Equatable {
        /// Answer the reply AppKit is waiting on; it resumes the termination it
        /// began and deferred.
        case deferredReply
        /// Ask AppKit to terminate — nothing deferred, so nothing is waiting.
        case terminate
    }

    /// Runs the save pass, then ends the termination it ran for.
    ///
    /// The single body both passes share: one this controller started for a
    /// quit the app initiated, and one the gate started for a termination
    /// AppKit began. They differ only in the ending: whether AppKit is waiting
    /// on a deferred reply when the pass finishes.
    ///
    /// The one site that starts the pass, and it begins the library's
    /// termination first, so from then on admission
    /// refuses every operation the pass did not ask for — the launch
    /// auto-start's next guest, a create's start-after-create, a user's verb —
    /// and the pass never has to chase a guest brought up behind it.
    private func runSavePassThenEndTermination(owesDeferredReply: Bool) {
        savePass = .running(owesDeferredReply: owesDeferredReply)
        viewModel.beginTermination()
        viewModel.abandonWorkForTermination()
        Task { @MainActor in
            await self.runTerminationSavePass()
            // A drop/odoc delivered during the async save window above can
            // register a fresh arrival, and a guest still running can begin a
            // drag out, so sweep again before leaving: a staged tree would wait
            // for the next launch's reclaim, and a drag's promises would be
            // resolved on the way out.
            self.viewModel.abandonWorkForTermination()
            let ending: TerminationEnding =
                self.savePass == .running(owesDeferredReply: true) ? .deferredReply : .terminate
            self.savePass = .completed
            self.endTermination(ending)
        }
    }

    // MARK: - Save Pass

    /// Save-suspends every VM a quit saves, one session at a time, and waits
    /// out whatever a quit must not exit through whenever nothing is left to
    /// save.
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
