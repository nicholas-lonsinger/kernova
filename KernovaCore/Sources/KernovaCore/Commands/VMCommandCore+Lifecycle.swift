import Foundation
import KernovaAgentHost
import KernovaCommandModel
import KernovaLogging

/// The lifecycle verbs: everything that moves a VM between resting and
/// running, plus the guest-setup pipelines a first start owes.
extension VMCommandCore {
    // MARK: - Start

    /// Starts the VM, running whatever guest setup it still owes first.
    ///
    /// A VM already coming up is not refused: the call joins the bring-up in
    /// flight and answers by its outcome. `recovery` cold-boots a stopped macOS
    /// guest into macOS Recovery, and asks for a different guest than a boot
    /// already under way, so it refuses that one as busy rather than joining.
    ///
    /// Puts nothing in front of the user: a bring-up is not a request to look
    /// at the guest, which is what ``open(_:)`` asks for.
    ///
    /// A VM still owing its guest the macOS account it was set up with refuses
    /// with ``CommandError/guestAccountPasswordRequired(_:)``, which each door
    /// turns into the question it can ask (``VMConsentPolicy``) and answers with
    /// ``provideGuestAccountPassword(_:password:)`` or
    /// ``skipGuestAccount(_:)`` before starting again. A recovery boot asks
    /// nothing: it is not the boot macOS reads an account on.
    ///
    /// Another active VM sharing the machine identity refuses it, asking for
    /// ``ConfirmationKind/startBesideSharedMachineIdentity`` instead where the
    /// user allows starting one anyway; `consent` carries that answer.
    ///
    /// Another active VM using the VM's MAC address on the network it would
    /// join refuses it with ``CommandError/stepRequired(_:)``, routing through
    /// the changes to the VM's network it can take first.
    ///
    /// Another active VM having open an external disk image the VM would open
    /// refuses it with ``CommandError/conflict(vm:with:reason:)``, unless both
    /// have it read-only.
    ///
    /// - Returns: The identifier of the VM it started.
    @discardableResult
    package func start(_ selector: VMSelector, recovery: Bool, consent: Consent) async throws -> UUID {
        let instance = try resolve(selector)
        do {
            try await startNow(
                instance, recovery: recovery, policy: .command(VMIdentityOverride(consent))
            ).value()
        } catch {
            throw bringUpFailure(error, verb: .start, on: instance)
        }
        return instance.id
    }

    /// What a start may begin beyond the bring-up itself: two independent
    /// facts, whether anyone attends it and what it can do about another
    /// active VM sharing its machine identity.
    struct StartPolicy: Sendable, Equatable {
        /// Whether somebody asked for this VM's start in particular.
        let presence: VMBringUpPresence
        /// What this start can do about another active VM sharing its machine
        /// identity.
        let identity: VMIdentityOverride

        /// Someone asked for this start, and `identity` is what they can do
        /// about a VM sharing its machine identity.
        static func command(_ identity: VMIdentityOverride) -> StartPolicy {
            StartPolicy(presence: .attended, identity: identity)
        }

        /// A start of a whole set of VMs asked for it — a group action, or the
        /// launch pass over the VMs marked to start automatically
        /// (``VMHostState/startsAutomaticallyOnLaunch``): whoever asked is told
        /// what a VM's start would ask, but nobody watches each VM come up.
        static let group = StartPolicy(presence: .unattended, identity: .askable)
    }

    /// What an unattended start throws for a VM whose start would begin the
    /// guest setup it still owes, which only a start someone attends begins.
    struct UnattendedGuestSetupRefusal: Error {}

    /// Decides the start `instance`'s state names and launches it, resolving
    /// `outcome` when its bring-up ends — the one start path, whoever asked:
    /// the user's Start, the boot a guest setup chains, a create's and the
    /// launch pass's auto-start, and Restart's boot.
    ///
    /// Synchronous from the decision to the launch, so what admission decided
    /// is what launches, and one a follow-up drains holds the VM before the
    /// step that freed it ends. A bring-up already in flight that the start
    /// joins forwards its outcome to `outcome`; a guest setup resolves
    /// `outcome` once it holds the VM, since the setup reports its own ending
    /// and chains the boot.
    ///
    /// Decided before anything else happens, so a busy VM refuses before the
    /// account question is raised. Throws the admission refusal as raised, or
    /// the account question
    /// (``CommandError/guestAccountPasswordRequired(_:)``), launching nothing.
    ///
    /// A start that meets its VM returning to the Ephemeral baseline — a revert
    /// holding it, or one this start's own admission found owed — waits it out
    /// (``VMActivity/attemptWaitingOutRestorations(_:resolving:_:)``) and is
    /// decided afresh once the revert lands; one that fails fails the start,
    /// which never boots what the revert was to discard.
    @discardableResult
    func startNow(
        _ instance: VMInstance, recovery: Bool, policy: StartPolicy,
        resolving outcome: VMOutcome = VMOutcome()
    ) throws -> VMOutcome {
        try instance.activity.attemptWaitingOutRestorations(
            .start(recovery: recovery), resolving: outcome
        ) { [weak self, weak instance] outcome in
            guard let self, let instance else { throw CancellationError() }
            try self.decideAndLaunchStart(
                instance, recovery: recovery, policy: policy, resolving: outcome)
        }
        return outcome
    }

    /// ``startNow(_:recovery:policy:resolving:)`` up to the decision and the
    /// launch it leads to.
    private func decideAndLaunchStart(
        _ instance: VMInstance, recovery: Bool, policy: StartPolicy, resolving outcome: VMOutcome
    ) throws {
        switch instance.activity.decide(
            .start(recovery: recovery), posture: .commit, identity: policy.identity)
        {
        case .refuse(let reason):
            if recovery, reason == .invalidState,
                instance.activity.decide(
                    .start(recovery: false), posture: .commit, identity: policy.identity) == .admit
            {
                throw CommandError.unsupported(capability: "starting in macOS Recovery")
            }
            throw VMAdmissionRefusal(refusal: reason)
        case .join(let running):
            logJoin(instance)
            readyDisplay?(instance, policy.presence)
            running.forward(to: outcome)
            return
        case .wait(let restoration):
            throw VMAwaitsRestoration(restoration: restoration)
        case .admit:
            break
        }
        let work = VMAdmission.startWork(recovery: recovery, facts: instance.admissionFacts)
        if policy.presence == .unattended, case .setup = work {
            throw UnattendedGuestSetupRefusal()
        }

        // Before the setup dispatch, so an install nobody answered for is
        // turned back rather than running and chaining a boot that is.
        let provisioning = try guestProvisioning(for: instance, work: work)

        switch work {
        case .setup:
            // The setup pipeline chains the boot that spends the account, and
            // reads the answer where this did.
            try runGuestSetup(on: instance, identity: policy.identity)
            outcome.resolve(.success(()))
        case .guestStart(let kind):
            try lifecycle.launchStart(
                instance, kind, identity: policy.identity, provisioning: provisioning,
                resolving: outcome,
                beforeBoot: { [weak self] in self?.applyMatchWindowBootResolution($0) },
                afterBoot: { [weak self] permit, route in
                    try self?.retractDeliveredGuestAccount(permit, route: route)
                })
            // After the commit and before the body's first turn, which applies
            // the boot geometry: a pop-out VM's window is what
            // `displayBootSurface` measures, and readying is what opens it.
            readyDisplay?(instance, policy.presence)
        }
    }

    /// A start someone asked for that nobody waits on, as a follow-up on
    /// `instance` — joining a bring-up already in flight or a start already
    /// queued, and otherwise decided afresh when it drains, under `identity`.
    ///
    /// A failure is reported the way a direct start's is, the
    /// removable-attachment recovery included.
    func startFollowUp(_ instance: VMInstance, identity: VMIdentityOverride) -> VMFollowUp {
        VMFollowUp(scope: .vm, rank: .ordinary, work: .start, request: .start(recovery: false)) {
            [weak self, weak instance] outcome in
            guard let self, let instance else { throw CancellationError() }
            try self.startNow(instance, recovery: false, policy: .command(identity), resolving: outcome)
        }
        .reportingFailure { [weak self, weak instance] error in
            guard let self, let instance else { return }
            self.report(self.bringUpFailure(error, verb: .start, on: instance), on: instance)
        }
    }

    /// Ends the account the boot that came up by `route` delivered, as a write
    /// of that start.
    ///
    /// The cold boot is the one that spent the window, whether or not it
    /// carried an account: the other two routes never reach the one boot
    /// ``GuestStartRoute/deliversGuestProvisioning`` names. A retraction that
    /// does not land fails the start that spent it — the VM stays up, and the
    /// password is kept with the intent it answers.
    private func retractDeliveredGuestAccount(
        _ permit: borrowing VMEditPermit, route: GuestStartRoute
    ) throws {
        let instance = permit.instance
        guard route == .coldBoot, instance.configuration.pendingGuestAccount != nil else { return }
        guard case .saved = library.retractGuestAccount(permit) else {
            throw CommandError.operationFailed(
                verb: .start,
                message:
                    "\u{201C}\(instance.name)\u{201D} started, but Kernova could not record that the boot that delivers its macOS account has run."
            )
        }
    }

    /// Records that a request joined the bring-up already in flight for
    /// `instance`, which answers it with what it answers its own caller.
    private func logJoin(_ instance: VMInstance) {
        logger.log(
            .notice,
            "Joining the bring-up already in flight for '\(instance.name, privacy: .public)'")
    }

    // MARK: - Guest Account

    /// What this start hands the guest for the account its VM owes — `nil` when
    /// it hands nothing, refusing when nobody has answered for it.
    ///
    /// Read from the VM's own state rather than from the call
    /// (``VMCapabilityCatalog/guestAccountState(of:)``): the answer is held for
    /// the VM by whoever supplied it, and a start that finds none refuses. Every
    /// door reaches this, which is what makes the rule uniform — whichever one
    /// can ask turns the refusal into its own question
    /// (``VMConsentPolicy/runGatheringGuestAccount(prompting:_:)``), and one
    /// that cannot passes the refusal to whoever called it.
    ///
    /// Reading the answer does not consume it: what spends the account is a boot
    /// that came up, so a start that fails before one leaves both halves where
    /// they were and its retry neither asks again nor has to.
    ///
    /// Only the cold boot ``GuestStartRoute/deliversGuestProvisioning`` names
    /// reads anything — or the guest setup that chains one: a recovery boot
    /// and a restore both carry no account and spend no window, so neither
    /// asks for one, and the question is put to the bring-up the start itself
    /// performs, so what is read here and what the boot does cannot disagree.
    func guestProvisioning(
        for instance: VMInstance, work: VMAdmission.StartWork
    ) throws -> GuestProvisioningCredentials? {
        let deliversAccount: Bool =
            switch work {
            case .setup: true
            case .guestStart(let start): GuestStartRoute(start).deliversGuestProvisioning
            }
        guard deliversAccount else { return nil }
        switch capabilities.guestAccountState(of: instance) {
        case .none:
            return nil
        case .owed(let account):
            throw owedGuestAccount(account, on: instance)
        case .answered(let account, let password):
            return GuestProvisioningCredentials(intent: account, password: password.value)
        }
    }

    /// Refuses an owed account before anything else happens, for a verb whose
    /// own work would be the wrong thing to do on the way to a refused start.
    func refuseOwedGuestAccount(_ instance: VMInstance) throws {
        guard case .owed(let account) = capabilities.guestAccountState(of: instance) else { return }
        throw owedGuestAccount(account, on: instance)
    }

    /// The refusal asking for `account`, logged as it is raised.
    private func owedGuestAccount(
        _ account: GuestAccountIntent, on instance: VMInstance
    ) -> CommandError {
        logger.log(
            .notice,
            "Refused to start '\(instance.name, privacy: .public)': nobody has answered for the account '\(account.username, privacy: .public)' it was set up with"
        )
        return .guestAccountPasswordRequired(
            GuestAccountPrompt(
                vm: summary(instance), username: account.username, fullName: account.fullName,
                message: Self.guestAccountMessage(vmName: instance.name, account: account)))
    }

    // MARK: - Answering for the Guest Account

    /// Holds `password` as the answer for the macOS account the VM owes its
    /// guest, so the next start creates it.
    ///
    /// Refuses ``CommandError/invalidArgument(_:)`` with Virtualization's own
    /// wording for a password macOS will not take, and for a VM that owes no
    /// account — there is nothing for the password to complete. Sets or
    /// replaces: an answer lost with the start that failed to spend it is
    /// supplied again the same way.
    ///
    /// In process only, as ``skipGuestAccount(_:)`` is: a password crossing a
    /// transport would be written into whatever the client keeps — a script's
    /// source, a shortcut's saved parameters, a shell history — so the app's own
    /// sheet is the one surface that gathers it.
    func provideGuestAccountPassword(_ selector: VMSelector, password: String) throws {
        let instance = try resolve(selector)
        try holdGuestAccountPassword(password, for: instance)
    }

    /// The account an answer would be about, or `nil` when there is none to
    /// answer for — an account already answered for included, which is what
    /// makes both verbs replace rather than refuse.
    private func guestAccountToAnswerFor(_ instance: VMInstance) -> GuestAccountIntent? {
        VMCapabilityCatalog.deliverableGuestAccount(of: instance.configuration)
    }

    /// Validates `password` against the account `instance` names and holds it.
    func holdGuestAccountPassword(_ password: String, for instance: VMInstance) throws {
        try holdGuestAccountPassword(password, for: instance.id, configuredAs: instance.configuration)
    }

    /// Validates `password` against the account `configuration` names and holds
    /// it for the VM identified by `id` — the one path an answer reaches a VM
    /// by, whether a door supplied it or a create carried it for the arrival
    /// that becomes the VM.
    ///
    /// Virtualization's verdict is taken here rather than at the boot: a
    /// password it turns down produces no account, and a boot that ran anyway
    /// would have spent the one window macOS reads one in on a typo. The
    /// swallow-and-warn in
    /// `MacOSGuestProvisioning.macOSStartOptions(bootIntoRecovery:guestOS:provisioning:)`
    /// stays as the last line of defence, where coming up unprovisioned beats
    /// not coming up at all.
    func holdGuestAccountPassword(
        _ password: String, for id: UUID, configuredAs configuration: VMConfiguration
    ) throws {
        guard let account = VMCapabilityCatalog.deliverableGuestAccount(of: configuration) else {
            throw CommandError.invalidArgument(
                "\u{201C}\(configuration.name)\u{201D} creates no macOS account, so there is no password to set."
            )
        }
        let credentials = GuestProvisioningCredentials(intent: account, password: password)
        if let refusal = library.virtualizationHost.guestAccountRefusal(credentials) {
            logger.log(
                .notice,
                "macOS turned down the password for the account '\(account.username, privacy: .public)' on '\(configuration.name, privacy: .public)'"
            )
            throw CommandError.invalidArgument(refusal.message)
        }
        library.holdGuestAccountPassword(GuestAccountPassword(password), for: id)
        logger.log(
            .notice,
            "Holding the password for the account '\(account.username, privacy: .public)' '\(configuration.name, privacy: .public)' was set up with"
        )
    }

    /// Ends the macOS account the VM owes its guest, so the next start creates
    /// none and asks nothing.
    ///
    /// macOS asks for an account in Setup Assistant instead. Refuses a VM that
    /// owes none, as ``provideGuestAccountPassword(_:password:)`` does, and is
    /// in process for the reason stated there: the two are one answer.
    func skipGuestAccount(_ selector: VMSelector) throws {
        let instance = try resolve(selector)
        guard let account = guestAccountToAnswerFor(instance) else {
            throw CommandError.invalidArgument(
                "\u{201C}\(instance.name)\u{201D} creates no macOS account, so there is nothing to skip."
            )
        }
        logger.log(
            .notice,
            "Skipping the account '\(account.username, privacy: .public)' '\(instance.name, privacy: .public)' was set up with — macOS asks for one in Setup Assistant instead"
        )
        let write = try edit(.liveKeys, on: instance, verb: .start) { permit in
            library.retractGuestAccount(permit)
        }
        switch write {
        case .saved:
            return
        case .refused(let refusal):
            throw refusalError(refusal, on: instance, verb: .start)
        case .notSaved:
            throw CommandError.operationFailed(
                verb: .start,
                message:
                    "The account \u{201C}\(account.username)\u{201D} could not be skipped: the change to \u{201C}\(instance.name)\u{201D} was not saved."
            )
        }
    }

    /// What every surface is told about an account nobody has answered for.
    ///
    /// Names the account as the wizard gathered it, states the two facts a
    /// decision rests on — the boot creates it, and Kernova holds no password
    /// for it — and ends with the one remedy true wherever this is read, since
    /// the app can always ask. A door that can answer for itself adds its own
    /// way on top, as the `kernova` tool adds `--yes` to a consent refusal.
    private static func guestAccountMessage(vmName: String, account: GuestAccountIntent) -> String {
        "\u{201C}\(vmName)\u{201D} creates the macOS account \u{201C}\(account.fullName)\u{201D} "
            + "(\(account.username)) on its first boot, and Kernova doesn\u{2019}t save that "
            + "account\u{2019}s password. Start it in Kernova to enter the password, or to skip "
            + "setting up the account."
    }

    // MARK: - Boot Geometry

    /// Resizes a cold-booting VM's display to the surface it is about to appear
    /// on, persisting the result as a write of the start `permit` belongs to,
    /// before the VZ configuration is built.
    ///
    /// Left alone when a save file exists, which a changed display width or
    /// height fails to restore.
    private func applyMatchWindowBootResolution(_ permit: borrowing VMEditPermit) {
        let instance = permit.instance
        guard instance.configuration.displaySizesToWindow, !instance.hasSaveFile else { return }
        guard let surface = displayBootSurface?(instance) else {
            logger.log(
                .notice,
                "No measurable display surface for '\(instance.name, privacy: .public)' — booting at the configured resolution"
            )
            return
        }
        let hiDPI =
            instance.configuration.guestOS.supportsDisplayDensity
            && instance.configuration.displayHiDPI
        let scale = hiDPI ? surface.backingScaleFactor : 1
        let resolution = DisplayBootSizing.resolution(
            fittingPoints: surface.pointSize, backingScaleFactor: scale)
        switch library.updateConfiguration(permit, mutate: { $0.displayResolution = resolution }) {
        case .saved:
            break
        case .notSaved:
            logger.log(
                .warning,
                "Could not persist the window-fitted resolution for '\(instance.name, privacy: .public)' — booting at the previously saved resolution"
            )
        case .refused(let refusal):
            logger.log(
                .warning,
                "The window-fitted resolution for '\(instance.name, privacy: .public)' was refused — booting at the previously saved resolution: \(refusal.localizedDescription, privacy: .public)"
            )
        }
    }

    // MARK: - Bring-Up Failure

    /// Turns a bring-up failure into the refusal a surface renders: the
    /// removable attachment when one is at fault, the explained capacity
    /// message when the VM limit is, else the raw error.
    ///
    /// Shared by both bring-up verbs, because both assemble the same
    /// configuration from the same attachments before the guest comes up —
    /// a resume restoring a saved state fails over a missing disk exactly as a
    /// boot does. `verb` is what the user asked for, which is what the refusal
    /// names.
    func bringUpFailure(
        _ error: Error, verb: VMVerb, on instance: VMInstance
    ) -> CommandError {
        // A refusal, not a failure: the VM never left where it was, and
        // ``admissionRefusal(_:on:verb:)`` records it. A command error is
        // already in the vocabulary.
        if error is VMAdmissionRefusal || error is CommandError {
            return failure(error, verb: verb, on: instance)
        }
        logger.log(
            .error,
            "Failed to \(verb.rawValue, privacy: .public) '\(instance.name, privacy: .public)': \(error.localizedDescription, privacy: .public)"
        )
        return ranAndFailed(error, verb: verb, on: instance)
    }

    /// ``bringUpFailure(_:verb:on:)`` for a bring-up that ran and failed with
    /// `error` — neither a refusal nor already in the command vocabulary —
    /// unrecorded.
    func ranAndFailed(_ error: any Error, verb: VMVerb, on instance: VMInstance) -> CommandError {
        if let failure = bringUpFailedAttachment(from: error, verb: verb, on: instance) {
            return .failed(verb: verb, error: error, recovery: .removeStartFailedAttachment(failure))
        }
        if let explained = explainedFailure(for: error, verb: verb, on: instance) {
            return .operationFailed(
                verb: verb, title: explained.title, message: explained.message)
        }
        return .failed(verb: verb, error: error)
    }

    /// Maps a bring-up error to a ``StartFailedAttachment`` when it identifies
    /// an attachment the user can remove to get the VM running, or `nil` when
    /// the generic error is the right surface.
    ///
    /// Every way one entry can be unusable, not only the refused attach: an
    /// item that is gone, a path naming the wrong kind of item, one the VM may
    /// no longer read or write, and a share whose name Virtualization refuses
    /// all leave the same VM, with the same one entry to remove
    /// (``ConfigurationBuilderError/failedAttachment``).
    ///
    /// Two exclusions where removal is the wrong advice. A bundle-internal
    /// disk, because nothing re-creates its entry
    /// (``StartFailedAttachment``) — which covers `Disk.asif`, the disk a
    /// path-traversing entry is refused as, and an in-bundle disk the user
    /// created. And a VM's only disk, since removing it leaves nothing to start
    /// and an empty list would re-synthesize `Disk.asif`. A file another
    /// process keeps locked never arrives here: the start ends on
    /// ``VirtualizationError/fileLockHeld(label:underlying:)``, not a builder
    /// error.
    private func bringUpFailedAttachment(
        from error: Error, verb: VMVerb, on instance: VMInstance
    ) -> StartFailedAttachment? {
        guard let builderError = error as? ConfigurationBuilderError,
            let failed = builderError.failedAttachment
        else { return nil }
        // Confirm the entry is really in the list: an offer whose action could
        // only no-op leaves a button that appears to do nothing.
        switch failed.kind {
        case .storageDisk:
            guard let disk = storageDisk(id: failed.id, on: instance),
                !disk.isInternal, !instance.isSoleStorageDisk(disk)
            else { return nil }
        case .removableMedia:
            guard removableMediaItem(id: failed.id, on: instance) != nil else { return nil }
        case .sharedDirectory:
            guard sharedDirectory(id: failed.id, on: instance) != nil else { return nil }
        }
        return StartFailedAttachment(
            verb: verb, kind: failed.kind, reason: failed.reason, id: failed.id, label: failed.label,
            message: builderError.localizedDescription)
    }

    /// Maps a bring-up or install failure to a title and message naming its
    /// cause, or `nil` when the error's own description — and the title it
    /// names (``TitledError``) — is the right surface.
    private func explainedFailure(
        for error: Error, verb: VMVerb, on instance: VMInstance
    ) -> (title: String, message: String)? {
        guard VirtualizationFailure.isVirtualMachineLimitExceeded(error) else { return nil }
        let action = Self.bringUpLabel(for: instance, verb: verb)
        // The heading names the operation, the message names the control: a
        // resumed download's button says "Resume Download" and the operation is
        // still a download.
        let operation: String
        switch instance.startAction {
        case .start: operation = verb == .resume ? "Resume" : "Start"
        case .install, .resumeInstall: operation = "Install"
        case .download, .resumeDownload: operation = "Download"
        }
        let message: String
        switch instance.configuration.guestOS {
        case .macOS:
            message =
                "macOS allows at most two macOS virtual machines to run at once. Stop another macOS VM, then click \(action) to try again."
        case .linux:
            message =
                "The limit on running virtual machines has been reached. Stop another virtual machine, then click \(action) to try again."
        }
        return (title: "Couldn't \(operation) \u{201C}\(instance.name)\u{201D}", message: message)
    }

    /// What the control that brings this VM up is called: the Resume a VM
    /// holding a saved state offers, and the Start, Install or Download every
    /// other state does.
    ///
    /// `verb` is the bring-up that was asked for, so copy about a failed one
    /// names the control the user actually clicked.
    private static func bringUpLabel(for instance: VMInstance, verb: VMVerb) -> String {
        verb == .resume ? "Resume" : instance.startAction.label
    }

    // MARK: - Guest Setup

    /// Starts the guest-setup pipeline an `.initialBoot` (or `.error` with a
    /// surviving context) VM owes and, on success, chains an auto-boot.
    ///
    /// A permanent failure leaves the VM in `.error` so the banner keeps the
    /// message on screen; cancel and transient failures (the running-VM cap)
    /// return it to `.initialBoot` for a retry that resumes the download from
    /// the `.kernovadownload` bundle if present.
    ///
    /// The chained boot carries a confirmed `identity` on, since the user
    /// confirmed starting this VM beside one sharing its machine identity; it
    /// asks nobody, so an unconfirmed one is refused.
    private func runGuestSetup(on instance: VMInstance, identity: VMIdentityOverride) throws {
        try lifecycle.launchGuestSetup(on: instance, identity: identity) {
            [weak self, weak instance] result in
            guard let self, let instance else { return [] }
            return self.setupEnded(
                result, on: instance, bootIdentity: identity.unattended)
        }
    }

    /// Reports how a guest setup ended, at its ending commit, answering the
    /// boot a successful one owes — which that commit admits before any other
    /// request can be decided against the VM.
    private func setupEnded(
        _ result: Result<Void, any Error>, on instance: VMInstance,
        bootIdentity: VMIdentityOverride
    ) -> [VMFollowUp] {
        switch result {
        case .failure(is CancellationError):
            logger.log(
                .notice,
                "Setup cancelled for '\(instance.name, privacy: .public)' — VM remains in .initialBoot"
            )
            return []
        case .failure(let error):
            if let explained = explainedFailure(for: error, verb: .start, on: instance) {
                report(
                    .operationFailed(
                        verb: .start, title: explained.title, message: explained.message),
                    on: instance)
            } else {
                report(failure(error, verb: .start, on: instance), on: instance)
            }
            return []
        case .success:
            break
        }
        // Before the boot, which would otherwise ask about an account this is
        // about to end: the setup that just landed is the first thing to read
        // the guest's real version. A drop that does not land stops the chain,
        // since the boot would ask about that account.
        do {
            try dropGuestAccountBelowProvisioningFloor(on: instance)
        } catch {
            report(
                .failed(verb: .start, error: error),
                on: instance)
            return []
        }
        return [startFollowUp(instance, identity: bootIdentity)]
    }

    /// Drops the account a VM owes when the guest a finished setup produced
    /// cannot act on one.
    ///
    /// The image the install ran from is the first authoritative reading of the
    /// guest's version — the account was offered against a filename, and a
    /// pinned URL or a picked file can name anything. Dropped rather than
    /// refused: the install has already landed, and there is no per-VM editor to
    /// turn the intent off with.
    private func dropGuestAccountBelowProvisioningFloor(on instance: VMInstance) throws {
        guard instance.configuration.pendingGuestAccount != nil,
            !MacOSGuestProvisioning.canProvision(instance.effectiveConfiguration)
        else { return }
        let image = instance.configuration.installedImage?.displayName ?? "the installed image"
        logger.log(
            .warning,
            "Dropping the guest account for '\(instance.name, privacy: .public)': \(image, privacy: .public) does not run the guest provisioning protocol"
        )
        try instance.activity.edit(.observations) { try library.retractGuestAccount($0).get() }
    }

    /// Cancels the in-progress guest setup — a macOS install, or a Linux
    /// installer image being fetched or verified.
    ///
    /// The VM returns to `.initialBoot` so a subsequent Start can resume, and the
    /// bundle is preserved — this is the non-destructive cancel. A VM with no
    /// setup in flight refuses.
    package func cancelGuestSetup(_ selector: VMSelector, consent: Consent) throws {
        let instance = try resolve(selector)
        try require(.cancelGuestSetup, on: instance)
        guard consent.covers(.cancelGuestSetup) else {
            throw CommandError.confirmationRequired(Self.cancelGuestSetupPrompt(instance))
        }
        logger.log(.info, "Cancelling setup for '\(instance.name, privacy: .public)'")
        do {
            // The setup operation's own ending owns the status transition and
            // the `setupState` cleanup.
            try instance.activity.cancel(.guestSetup)
        } catch {
            throw failure(error, verb: .cancelGuestSetup, on: instance)
        }
    }

    /// The confirmation a guest-setup cancel raises, worded for the step
    /// running now: a download's progress resumes, an install restarts from
    /// the beginning (the image stays cached), a verify or checksum is simply
    /// redone.
    package static func cancelGuestSetupPrompt(_ instance: VMInstance) -> ConfirmationPrompt {
        let title: String
        let message: String
        let confirmTitle: String
        // Only the install loses work: its progress restarts from the
        // beginning. A kept image and a resumable download cost nothing.
        let confirmIsDestructive: Bool
        let dismissTitle: String
        switch instance.setupState?.currentStep?.id {
        case .install:
            title = "Cancel Installation?"
            message =
                "The installation will restart from the beginning the next time you start the virtual machine. The downloaded macOS image is cached, so you won't need to download it again."
            confirmTitle = "Cancel Installation"
            confirmIsDestructive = true
            dismissTitle = "Keep Installing"
        case .verify:
            title = "Cancel Verification?"
            message =
                "The downloaded image is kept, and it will be checked again the next time you start the virtual machine."
            confirmTitle = "Cancel Verification"
            confirmIsDestructive = false
            dismissTitle = "Keep Verifying"
        case .checksum:
            title = "Cancel Checksum?"
            message =
                "The downloaded image is kept, and its checksum will be computed the next time you start the virtual machine."
            confirmTitle = "Cancel Checksum"
            confirmIsDestructive = false
            dismissTitle = "Keep Computing"
        case .download, nil:
            title = "Cancel Download?"
            message =
                "The download progress will be saved and resumed the next time you start the virtual machine."
            confirmTitle = "Cancel Download"
            confirmIsDestructive = false
            dismissTitle = "Keep Downloading"
        }
        return ConfirmationPrompt(
            kind: .cancelGuestSetup, title: title, message: message, confirmTitle: confirmTitle,
            confirmIsDestructive: confirmIsDestructive, dismissTitle: dismissTitle)
    }

    // MARK: - Stop

    /// Stops the VM the way `disposition` names.
    ///
    /// A live-paused guest cannot receive an ACPI shutdown, so `.graceful`
    /// there refuses with ``CommandError/stepRequired(_:)``, naming the resume.
    /// `.force` always asks: it loses what the guest hasn’t saved to disk. `.anyway` asks
    /// too, and refuses as a step a guest whose agents do not offer it.
    ///
    /// `timeout` seconds bounds a wait for the session to end — the guest
    /// powering off, or anything else ending it — refusing with
    /// ``CommandError/timedOut(vm:verb:seconds:)`` and touching nothing when
    /// it expires; `nil` returns as soon as the guest has been asked to go
    /// down. Only a door whose caller is sitting there waiting supplies one: a
    /// user watching a window can see the guest is taking its time and stop
    /// it themselves.
    ///
    /// - Returns: The identifier of the VM it stopped.
    @discardableResult
    package func stop(
        _ selector: VMSelector, disposition: StopDisposition, consent: Consent,
        timeout: TimeInterval?
    ) async throws -> UUID {
        try Self.requireUsable(timeout)
        let instance = try resolve(selector)
        try await stop(instance, disposition: disposition, consent: consent, timeout: timeout)
        return instance.id
    }

    /// Takes the guest down, waiting out the power-off only for a caller that
    /// asked to be told whether it happened.
    ///
    /// Without a `timeout` the verb is the shutdown *request*: once it is sent
    /// the guest goes down in its own time, which is what every in-app Stop
    /// means. With one, the wait is the verb — and a guest that ignores the
    /// request refuses rather than escalating, because terminating it is a
    /// separate decision with separate consent.
    ///
    /// A Force Stop is the termination itself, so its verb is waiting for it
    /// to end (``awaitForceStop(_:of:within:)``), which `timeout` bounds
    /// when given.
    func stop(
        _ instance: VMInstance, disposition: StopDisposition, consent: Consent,
        timeout: TimeInterval?
    ) async throws {
        do {
            if let forceStop = try await requestStop(instance, disposition: disposition, consent: consent) {
                try await awaitForceStop(forceStop, of: instance, within: timeout)
                return
            }
            guard let timeout else { return }
            try await awaitPowerOff(instance, within: timeout)
        } catch let passed as DeadlinePassed {
            throw passed.refusal(vm: summary(instance), verb: .stop)
        }
    }

    /// Asks the guest to go down the way `disposition` names, answering the
    /// outcome of the Force Stop it admitted or joined — `nil` for every other
    /// stop, the discard of a saved state included.
    private func requestStop(
        _ instance: VMInstance, disposition: StopDisposition, consent: Consent
    ) async throws -> VMOutcome? {
        switch disposition {
        case .graceful:
            // A VM holding a saved state has no guest to send the request to, so
            // this is not a shutdown at all: it deletes the suspended session
            // exactly as the force path does, and an Ephemeral VM's rolls the
            // disks back to the baseline on top of that. It passes the gate
            // alongside the VMs that do take a shutdown, and asks the same
            // consent the force path does — which is also what the UI asks at
            // every suspended Stop.
            try require(anyOf: [.stop, .discardSavedState], on: instance)
            // VZ rejects `requestStop()` on a paused VM ("Invalid virtual
            // machine state"), so a live-paused guest has to be resumed first
            // or terminated — each a request of its own.
            if instance.lifecycle.guestIsPaused {
                throw CommandError.stepRequired(pausedStopRefusal(instance))
            }
            guard consent.covers(.forceStop) || !instance.holdsSuspendedSession else {
                throw CommandError.confirmationRequired(Self.forceStopPrompt(instance))
            }
            guard let discard = instance.savedStateDiscard else {
                do {
                    try await lifecycle.requestStop(instance)
                } catch {
                    throw failure(error, verb: .stop, on: instance)
                }
                return nil
            }
            try await discardSavedState(instance, discard)
            return nil
        case .force:
            // Both capabilities, for the reason the graceful branch states: a
            // VM resting on a slot has nothing to terminate and this deletes
            // the suspended session instead. Gated before the consent, so a
            // machine Virtualization would refuse to stop is turned back
            // without first taking the user's agreement to terminate it.
            try require(anyOf: [.forceStop, .discardSavedState], on: instance)
            guard consent.covers(.forceStop) else {
                throw CommandError.confirmationRequired(Self.forceStopPrompt(instance))
            }
            guard let discard = instance.savedStateDiscard else {
                do {
                    return try lifecycle.forceStop(instance)
                } catch {
                    throw failure(error, verb: .stop, on: instance)
                }
            }
            try await discardSavedState(instance, discard)
            return nil
        case .anyway:
            try requireStopAnyway(instance, for: .stop)
            guard consent.covers(.stopAnyway) else {
                throw CommandError.confirmationRequired(Self.stopAnywayPrompt(instance))
            }
            do {
                try await lifecycle.requestStopIgnoringApps(instance)
            } catch is ShutdownIgnoringAppsUntaken {
                throw CommandError.stepRequired(Self.stopAnywayUnavailable(instance, verb: .stop))
            } catch {
                throw failure(error, verb: .stop, on: instance)
            }
            return nil
        }
    }

    /// Stop Anyway's gate, and Restart Anyway's: the catalog's refusal,
    /// explained in order — `verb`'s own admission, the paused guest, the
    /// agents' offer — before the consent is asked, so nobody agrees to what
    /// is then refused.
    private func requireStopAnyway(_ instance: VMInstance, for verb: VMVerb) throws {
        guard !capabilities.accepts(.stopAnyway, on: instance) else { return }
        try require(anyOf: [verb == .restart ? .restart : .stop], on: instance)
        if instance.lifecycle.guestIsPaused {
            throw CommandError.stepRequired(pausedStopRefusal(instance))
        }
        throw CommandError.stepRequired(Self.stopAnywayUnavailable(instance, verb: verb))
    }

    /// What macOS does at a shutdown that does not wait for apps, and no
    /// more: a guest shut down this way was seen to quit an app holding an
    /// unsaved document without asking, and to bring that document back
    /// through autosave at the next start
    /// (`docs/research/2026-11-03-macos-shutdown-without-waiting-for-apps.md`).
    private static let stopAnywayConsequence =
        "macOS shuts down without waiting for apps. Apps still open quit without asking to save."

    /// The confirmation Stop Anyway asks on every use.
    package static func stopAnywayPrompt(_ instance: VMInstance) -> ConfirmationPrompt {
        ConfirmationPrompt(
            kind: .stopAnyway,
            title: "Stop \u{201C}\(instance.name)\u{201D} Anyway?",
            message: stopAnywayConsequence,
            confirmTitle: "Stop Anyway",
            dismissTitle: "Cancel")
    }

    /// The confirmation Restart Anyway asks on every use: Stop Anyway's, and
    /// the start that follows.
    package static func restartAnywayPrompt(_ instance: VMInstance) -> ConfirmationPrompt {
        ConfirmationPrompt(
            kind: .restartAnyway,
            title: "Restart \u{201C}\(instance.name)\u{201D} Anyway?",
            message: "\(stopAnywayConsequence) Kernova then starts \u{201C}\(instance.name)\u{201D} again."
                + restartKeepsEphemeralSession(instance),
            confirmTitle: "Restart Anyway",
            dismissTitle: "Cancel")
    }

    /// The confirmation Force Restart asks on every use: Force Stop's
    /// termination, and the start that follows.
    package static func forceRestartPrompt(_ instance: VMInstance) -> ConfirmationPrompt {
        ConfirmationPrompt(
            kind: .forceRestart,
            title: "Force Restart \u{201C}\(instance.name)\u{201D}?",
            message:
                "\u{201C}\(instance.name)\u{201D} will be immediately terminated, then Kernova starts it again. "
                + StopDisposition.forceLossSentence + restartKeepsEphemeralSession(instance),
            confirmTitle: "Force Restart",
            dismissTitle: "Cancel")
    }

    /// The confirmation Cancel Restart asks of an Ephemeral Mode VM: with no
    /// boot owed, the session's end the shutdown request may still bring
    /// returns it to `baseline` rather than carrying the session on.
    package static func cancelRestartPrompt(_ instance: VMInstance, baseline: VMSnapshot) -> ConfirmationPrompt {
        let name = "\u{201C}\(instance.name)\u{201D}"
        return ConfirmationPrompt(
            kind: .cancelRestart,
            title: "Cancel the Restart of \(name)?",
            message:
                "Kernova won\u{2019}t start \(name) again when its guest shuts down, and the shutdown request "
                + "already sent can\u{2019}t be taken back. \(name) is ephemeral, so if its guest shuts down it "
                + "returns to \u{201C}\(baseline.name)\u{201D}: its session, and everything changed inside the "
                + "guest during it, are discarded.",
            confirmTitle: "Cancel Restart",
            dismissTitle: "Keep Restart")
    }

    /// What a restart's prompt says of an Ephemeral Mode VM, where the
    /// matching stop's says it returns to its baseline: the session the boot
    /// continues keeps its changes (``VMFollowUp/Scope/afterSession(_:)``).
    private static func restartKeepsEphemeralSession(_ instance: VMInstance) -> String {
        guard let baseline = instance.ephemeralBaselineSnapshot else { return "" }
        return " It is ephemeral, and a restart keeps its session rather than returning it to "
            + "\u{201C}\(baseline.name)\u{201D}."
    }

    /// The refusal of a Stop Anyway or Restart Anyway, `verb`, no agent of the
    /// guest offers: only a macOS guest's agent installed "For everyone",
    /// connected, runs it.
    static func stopAnywayUnavailable(_ instance: VMInstance, verb: VMVerb) -> StepRequirement {
        StepRequirement(
            title: verb == .restart ? "Can\u{2019}t Restart Anyway" : "Can\u{2019}t Stop Anyway",
            message:
                "\u{201C}\(instance.name)\u{201D} can\u{2019}t shut down without waiting for apps. That takes a "
                + "macOS guest with the Kernova agent installed \u{201C}For everyone\u{201D} and connected.")
    }

    /// Takes the stop's `discard` of the saved state `instance` holds.
    ///
    /// An Ephemeral Mode VM's is the revert to its baseline: deleting the save
    /// file alone would leave the guest's disks as the session left them — the
    /// opposite of what the mode promises. Throws what the revert failed with:
    /// the caller asked for a stop, and a baseline that did not come back is
    /// not one.
    private func discardSavedState(
        _ instance: VMInstance, _ discard: VMSavedStateDiscard
    ) async throws {
        switch discard {
        case .deletesSaveFile:
            do {
                try lifecycle.discardSavedState(instance)
            } catch {
                throw failure(error, verb: .stop, on: instance)
            }
        case .revertsToBaseline(let baseline):
            logger.log(
                .notice,
                "Reverting ephemeral VM '\(instance.name, privacy: .public)' to its baseline '\(baseline.name, privacy: .public)'"
            )
            try await awaitRevert(instance, startRevert(instance, to: baseline))
        }
    }

    /// The refusal a paused VM's graceful stop raises: the guest receives the
    /// shutdown request only awake, so it takes a resume first, or a force
    /// stop instead.
    func pausedStopRefusal(_ instance: VMInstance) -> StepRequirement {
        StepRequirement(
            message:
                "\u{201C}\(instance.name)\u{201D} is paused, so it can\u{2019}t receive a shutdown request. Resume it first, or force stop it, which loses \(StopDisposition.forceLoss).",
            routes: [StepRoute(title: "Resume", steps: [.resume(vm: summary(instance))], ending: .refusedVerb)])
    }

    /// Resumes a paused guest, which takes the shutdown request only awake:
    /// restart's first step, which the caller asked of a running VM whatever
    /// its pause.
    private func resumeForShutdown(_ instance: VMInstance) async throws {
        guard instance.lifecycle.guestIsPaused else { return }
        do {
            try await lifecycle.launchResume(instance).value()
        } catch {
            throw failure(error, verb: .stop, on: instance)
        }
    }

    /// What discarding an Ephemeral Mode VM's saved state does — a revert to
    /// `baseline` — in the words every refusal or question naming it uses.
    static func ephemeralDiscardSentences(_ instance: VMInstance, baseline: VMSnapshot) -> String {
        "\u{201C}\(instance.name)\u{201D} is ephemeral, so it returns to "
            + "\u{201C}\(baseline.name)\u{201D}. \(suspendedSessionLost)"
    }

    private static let suspendedSessionLost =
        "The suspended session, and everything changed inside the guest during it, are discarded."

    /// The refusal a force stop raises, worded for what it actually discards.
    package static func forceStopPrompt(_ instance: VMInstance) -> ConfirmationPrompt {
        // Read without reference to what the VM is resting on: every route out
        // of here — the termination, the discard of a suspended session, and
        // the Stop alternative — ends the session with the baseline
        // revert, as a guest that shut itself down does
        // (``ephemeralBaselineRevert(for:)``). The termination and the
        // shutdown each cancel a Restart waiting on the session at their
        // admission, so none continues into its boot.
        let ephemeralBaseline = instance.ephemeralBaselineSnapshot
        // A VM resting on a slot is not terminated at all — this deletes the
        // suspended session, which an Ephemeral VM performs as the revert, so
        // the button names that outcome rather than the deletion it isn't.
        let discardsSavedState = instance.holdsSuspendedSession
        let revertsInsteadOfTerminating = discardsSavedState && ephemeralBaseline != nil
        let terminated = "\u{201C}\(instance.name)\u{201D} will be immediately terminated."

        let message: String
        switch (discardsSavedState, ephemeralBaseline) {
        case (true, let baseline?):
            message = ephemeralDiscardSentences(instance, baseline: baseline)
        case (true, nil):
            message =
                "\u{201C}\(instance.name)\u{201D} has its state saved to disk. Discarding will permanently delete the saved state."
        case (false, let baseline?):
            message =
                "\(terminated) It is ephemeral, so it returns to "
                + "\u{201C}\(baseline.name)\u{201D}. " + StopDisposition.forceLossSentence
        case (false, nil):
            message = "\(terminated) \(StopDisposition.forceLossSentence)"
        }

        let confirmTitle: String
        if discardsSavedState {
            confirmTitle = revertsInsteadOfTerminating ? "Revert to Baseline" : "Discard"
        } else {
            // The user asked to terminate, not to revert — the revert is a
            // consequence the message names rather than the command.
            confirmTitle = "Force Stop"
        }
        // A paused VM's graceful stop is refused until it resumes, so offering
        // it here would offer a refusal.
        let alternatives =
            instance.activity.decide(.sessionAction(.requestStop), posture: .commit) == .admit
                && !instance.lifecycle.guestIsPaused
            ? [ConfirmationAlternative(title: "Stop", disposition: .graceful)]
            : []
        let title: String
        if revertsInsteadOfTerminating, let baseline = ephemeralBaseline {
            // The discard *is* a revert to that snapshot, so it asks in the
            // words `revertPrompt` asks in.
            title = "Revert \u{201C}\(instance.name)\u{201D} to \u{201C}\(baseline.name)\u{201D}?"
        } else if discardsSavedState {
            title = "Discard the Saved State of \u{201C}\(instance.name)\u{201D}?"
        } else {
            title = "Force Stop \u{201C}\(instance.name)\u{201D}?"
        }
        return ConfirmationPrompt(
            kind: .forceStop,
            title: title,
            message: message,
            confirmTitle: confirmTitle,
            dismissTitle: "Cancel",
            alternatives: alternatives)
    }

    // MARK: - Pause / Resume / Suspend

    package func pause(_ selector: VMSelector) async throws {
        let instance = try resolve(selector)
        do {
            try await lifecycle.pause(instance)
        } catch {
            logger.log(
                .error,
                "Failed to pause '\(instance.name, privacy: .public)': \(error.localizedDescription, privacy: .public)"
            )
            throw failure(error, verb: .pause, on: instance)
        }
    }

    /// A hot resume of a live-paused VM, or the restore of the saved state one
    /// holds — joining a restore already in flight.
    ///
    /// Presents nothing, and refuses a shared machine identity, a MAC address
    /// and a disk image another active VM has open, as
    /// ``start(_:recovery:consent:)`` does.
    package func resume(_ selector: VMSelector, consent: Consent) async throws {
        let instance = try resolve(selector)
        do {
            try await resume(instance, policy: .command(VMIdentityOverride(consent)))
        } catch {
            throw bringUpFailure(error, verb: .resume, on: instance)
        }
    }

    /// Resumes `instance` under `policy` — throwing what the bring-up threw,
    /// unmapped, but for a refusal, which is raised in the command vocabulary.
    func resume(_ instance: VMInstance, policy: StartPolicy) async throws {
        try await launchResume(instance, policy: policy).value()
    }

    /// ``resume(_:policy:)`` up to the launch: the bring-up admitted, or
    /// joined, before this returns, its end resolving `outcome` — or, as a
    /// start does, waiting out its VM's return to the Ephemeral baseline.
    @discardableResult
    func launchResume(
        _ instance: VMInstance, policy: StartPolicy, resolving outcome: VMOutcome = VMOutcome()
    ) throws -> VMOutcome {
        try instance.activity.attemptWaitingOutRestorations(.resume, resolving: outcome) {
            [weak self, weak instance] outcome in
            guard let self, let instance else { throw CancellationError() }
            try self.decideAndLaunchResume(instance, policy: policy, resolving: outcome)
        }
        return outcome
    }

    /// ``launchResume(_:policy:resolving:)`` up to the decision and the
    /// launch it leads to.
    private func decideAndLaunchResume(
        _ instance: VMInstance, policy: StartPolicy, resolving outcome: VMOutcome
    ) throws {
        let decision = instance.activity.decide(.resume, posture: .commit, identity: policy.identity)
        switch decision {
        case .refuse(let reason):
            throw admissionRefusal(reason, on: instance, verb: .resume)
        case .join(let running):
            logJoin(instance)
            readyDisplay?(instance, policy.presence)
            running.forward(to: outcome)
            return
        case .wait(let restoration):
            throw VMAwaitsRestoration(restoration: restoration)
        case .admit:
            break
        }
        // A restore readies the display as every start does.
        if VMAdmission.resumeWork(instance.lifecycle.settled) == .hot { readyDisplay?(instance, policy.presence) }
        try launchResumeOrRestore(instance, policy: policy, resolving: outcome)
    }

    /// Launches the Resume `instance`'s state names, resolving `outcome`: the
    /// restore of the saved state it holds — which is what a start of that VM
    /// performs — or a hot resume from memory.
    @discardableResult
    private func launchResumeOrRestore(
        _ instance: VMInstance, policy: StartPolicy, resolving outcome: VMOutcome = VMOutcome()
    ) throws -> VMOutcome {
        switch VMAdmission.resumeWork(instance.lifecycle.settled) {
        case .restore:
            return try startNow(instance, recovery: false, policy: policy, resolving: outcome)
        case .hot:
            try lifecycle.launchResume(instance, resolving: outcome)
            return outcome
        }
    }

    /// Save-suspends the VM to its bundle's suspend slot.
    ///
    /// - Returns: The identifier of the VM it suspended.
    @discardableResult
    package func suspend(_ selector: VMSelector) async throws -> UUID {
        let instance = try resolve(selector)
        try await suspend(instance)
        return instance.id
    }

    func suspend(_ instance: VMInstance, origin: VMRequestOrigin = .newWork) async throws {
        do {
            try await lifecycle.save(instance, origin: origin)
        } catch {
            logger.log(
                .error,
                "Failed to save '\(instance.name, privacy: .public)': \(error.localizedDescription, privacy: .public)"
            )
            throw failure(error, verb: .suspend, on: instance)
        }
    }

    // MARK: - Restart

    /// Takes the guest down the way `disposition` names and starts it again
    /// once its session has ended, bringing it back up the way
    /// ``start(_:recovery:consent:)`` would.
    ///
    /// Composed rather than a VZ operation of its own, so it inherits every
    /// gate and refusal the stop it takes and the start already state:
    /// `.graceful` is offered where Stop is and resumes a paused guest first,
    /// `.anyway` where Stop Anyway is, and `.force` where Force Stop is. The
    /// two that are not graceful ask on every use, as their stops do.
    ///
    /// The boot is the continuation of the session being ended
    /// (``VMFollowUp/Scope/afterSession(_:)``): the step that rests the VM
    /// admits it before anything else, so nothing can be decided against the
    /// VM in between and nothing here waits for the VM to come free. The
    /// session's changes pass to the session the boot brings up, so a restart
    /// is one action that keeps the guest as it was, as a reboot inside the
    /// guest does — an Ephemeral Mode VM's end owes no baseline revert,
    /// however the session ends once the boot is owed: the guest honouring
    /// the shutdown this asked for, the termination, or the guest stopping or
    /// failing on its own. A boot refused there, or one that fails before the
    /// guest executes, leaves the VM at rest, and the session settles as any
    /// other end does.
    ///
    /// Another end of the session someone asks for from any door — a Stop,
    /// Stop Anyway, Force Stop, Suspend or revert — cancels the restart, and
    /// so does Cancel Restart (``cancelRestart(_:consent:)``): its admission
    /// withdraws the boot (``VMFollowUp/Scope/afterSession(_:)``), the
    /// session's end settles as one no restart is owed does, and this refuses
    /// with ``CommandError/restartWithdrawn(vm:_:)``: at once while it waits
    /// for the power-off, and, withdrawn while its own shutdown request is
    /// being sent or its own termination is in flight, once that returns,
    /// whatever it returns.
    ///
    /// The power-off is the one wait, and what a `timeout` bounds; without
    /// one it is unbounded, matching what a graceful shutdown means. A guest
    /// whose session is still live when the wait fails refuses with
    /// ``CommandError/timedOut(vm:verb:seconds:)``, neither restarted nor
    /// terminated behind the user's back: the owed boot is withdrawn. Once
    /// the session has ended, the boot is owed whatever the wait reported, and
    /// is awaited. A VM deleted in the meantime is refused by the bring-up it
    /// would have got.
    ///
    /// A VM still owing its guest the account it was set up with is refused
    /// before the stop. Running is not evidence the window is spent — an
    /// install can finish and the guest be booted into Recovery, which reads no
    /// account — and finding that out after the guest is down would leave the
    /// VM powered off half way through a restart. Another active VM sharing
    /// the machine identity the boot would claim is refused, or asked about,
    /// before the stop for the same reason; `consent` answers it, and the boot
    /// carries that answer. A MAC address another active VM uses on the
    /// network is refused there too.
    ///
    /// - Returns: The identifier of the VM it restarted.
    @discardableResult
    package func restart(
        _ selector: VMSelector, disposition: StopDisposition, timeout: TimeInterval?,
        consent: Consent
    ) async throws -> UUID {
        try Self.requireUsable(timeout)
        let instance = try resolve(selector)
        try requireRestart(instance, disposition: disposition)
        // Before the stop, not at the boot half: a VM still owing its account
        // has a question outstanding, and discovering that after the guest is
        // down leaves it powered off mid-restart. Refused here it keeps
        // running, and the door that can ask answers and restarts again.
        try refuseOwedGuestAccount(instance)
        let identity = VMIdentityOverride(consent)
        let conflict = instance.identityConflict(
            for: .guestStart(.starting(recovery: false)), override: identity)
        if let conflict {
            throw admissionRefusal(.identityConflict(conflict), on: instance, verb: .restart)
        }
        switch disposition {
        case .graceful:
            try await resumeForShutdown(instance)
        case .anyway:
            guard consent.covers(.restartAnyway) else {
                throw CommandError.confirmationRequired(Self.restartAnywayPrompt(instance))
            }
        case .force:
            guard consent.covers(.forceRestart) else {
                throw CommandError.confirmationRequired(Self.forceRestartPrompt(instance))
            }
        }
        guard let sessionID = instance.activity.liveSessionID else {
            throw admissionRefusal(.invalidState, on: instance, verb: .restart)
        }
        // A start request, so a second restart's boot owed to the same end
        // joins this one rather than meeting the VM this one brought up.
        let boot = VMFollowUp(
            scope: .afterSession(sessionID), rank: .ordinary, work: .restartBoot,
            request: .start(recovery: false)
        ) {
            [weak self, weak instance] outcome in
            guard let self, let instance else { throw CancellationError() }
            // Asks nobody: the boot runs once the guest is down, after the
            // call that asked has moved on.
            try self.startNow(
                instance, recovery: false, policy: .command(identity.unattended), resolving: outcome)
        }
        do {
            try await endSession(instance, disposition: disposition, continuingWith: boot, within: timeout)
            try await awaitPowerOff(instance, within: timeout, owing: boot)
        } catch {
            // The session ending is what the boot is owed to, so once it has
            // ended the boot is under way whatever this wait reported. While
            // it is live, a boot still owed goes with this failure, and one
            // another request withdrew meanwhile is what this restart reports.
            // Either is reported as the VM stands once the boot is withdrawn.
            guard instance.activity.liveSessionID != sessionID else {
                instance.activity.withdraw(boot)
                if case .failure(let withdrawn as VMRestartWithdrawn)? = boot.outcome.result {
                    throw CommandError.restartWithdrawn(vm: summary(instance), withdrawn)
                }
                guard let passed = error as? DeadlinePassed else { throw error }
                throw passed.refusal(vm: summary(instance), verb: .restart)
            }
        }
        do {
            try await boot.outcome.value()
        } catch let withdrawn as VMRestartWithdrawn {
            throw CommandError.restartWithdrawn(vm: summary(instance), withdrawn)
        } catch {
            throw bringUpFailure(error, verb: .start, on: instance)
        }
        return instance.id
    }

    /// Cancel Restart: withdraws every restart owed to the end of the VM's
    /// live session (``VMActivity/cancelRestart()``), each of which then
    /// refuses with ``CommandError/restartWithdrawn(vm:_:)``. The guest is
    /// sent nothing, so a shutdown request it already received still stands,
    /// and the VM rests wherever that session's end leaves it.
    ///
    /// Refused while Kernova is still sending the restart's shutdown request
    /// or ending the session itself (``VMAdmission/Request/cancelRestart``).
    /// An Ephemeral Mode VM, whose session's end then returns it to its
    /// baseline, asks first unless `consent` covers
    /// ``ConfirmationKind/cancelRestart``.
    package func cancelRestart(_ selector: VMSelector, consent: Consent) throws {
        let instance = try resolve(selector)
        try require(.cancelRestart, on: instance)
        if let baseline = instance.ephemeralBaselineSnapshot, !consent.covers(.cancelRestart) {
            throw CommandError.confirmationRequired(Self.cancelRestartPrompt(instance, baseline: baseline))
        }
        do {
            try instance.activity.cancelRestart()
        } catch let refusal as VMAdmissionRefusal {
            throw admissionRefusal(refusal.refusal, on: instance, verb: .cancelRestart)
        }
    }

    /// Refuses a restart `disposition` the VM does not take now, in the words
    /// of the stop it would take — before anything else is asked, so nobody
    /// answers a question for a restart that is then refused.
    private func requireRestart(_ instance: VMInstance, disposition: StopDisposition) throws {
        switch disposition {
        case .graceful:
            try require(.restart, on: instance)
        case .anyway:
            try requireStopAnyway(instance, for: .restart)
        case .force:
            guard !capabilities.accepts(.forceStop, on: instance) else { return }
            let reason: VMAdmission.Refusal =
                if case .refuse(let reason) = capabilities.decision(.forceStop, on: instance, posture: .commit) {
                    reason
                } else {
                    .invalidState
                }
            throw admissionRefusal(reason, on: instance, verb: .restart)
        }
    }

    /// Ends the session the way a restart's `disposition` names, owing `boot`
    /// to its end — waiting out a Force Stop, bounded by `timeout` when given.
    private func endSession(
        _ instance: VMInstance, disposition: StopDisposition, continuingWith boot: VMFollowUp,
        within timeout: TimeInterval?
    ) async throws {
        let forceStop: VMOutcome
        do {
            switch disposition {
            case .graceful:
                try await lifecycle.requestRestartStop(instance, ignoringApps: false, continuingWith: boot)
                return
            case .anyway:
                try await lifecycle.requestRestartStop(instance, ignoringApps: true, continuingWith: boot)
                return
            case .force:
                forceStop = try lifecycle.forceStop(instance, continuingWith: boot)
            }
        } catch is ShutdownIgnoringAppsUntaken {
            throw CommandError.stepRequired(Self.stopAnywayUnavailable(instance, verb: .restart))
        } catch {
            throw failure(error, verb: .stop, on: instance)
        }
        try await awaitForceStop(forceStop, of: instance, within: timeout)
    }

    /// Refuses a deadline no wait can honor, before anything is asked of the
    /// guest.
    static func requireUsable(_ timeout: TimeInterval?) throws {
        guard let timeout, !CommandTimeout.isUsable(timeout) else { return }
        throw CommandError.invalidArgument("A timeout is a number of seconds greater than zero.")
    }

    /// Suspends until the guest is off — its `VZVirtualMachine` gone from
    /// memory — or a restart's `boot` is no longer owed to its session's end,
    /// bounded by `seconds` when the caller named one.
    ///
    /// The power-off is the whole of what a shutdown request achieves and the
    /// whole of what a guest can refuse, so it is all a deadline here measures.
    /// A pause or a save keeps the memory live and satisfies nothing; work
    /// Kernova does behind the power-off is waited out separately, and without a
    /// deadline.
    ///
    /// - Throws: ``DeadlinePassed`` when the deadline passes first. Nothing
    ///   is undone and nothing is escalated: the VM is exactly where the
    ///   expiry found it.
    private func awaitPowerOff(
        _ instance: VMInstance, within seconds: TimeInterval?, owing boot: VMFollowUp? = nil
    ) async throws {
        let ended: @MainActor () -> Bool = {
            !instance.hasLiveVirtualMachine || boot.map { !instance.activity.owes($0) } == true
        }
        guard let seconds else {
            await waitForObservedChange(until: ended)
            return
        }
        let settled = await waitForObservedChange(
            until: ended, before: ObservedChangeDeadline(seconds: seconds, clock: clock))
        guard settled else {
            logger.log(
                .notice,
                "'\(instance.name, privacy: .public)' had not powered off \(seconds, privacy: .public)s after the shutdown request"
            )
            throw DeadlinePassed(seconds: seconds, processEnd: nil)
        }
    }

    /// Suspends until the Force Stop `stop` of `instance` ends — its session
    /// gone, or the stop failed — bounded by `seconds` when the caller named
    /// one, and rethrows how it failed.
    ///
    /// - Throws: ``DeadlinePassed`` when the deadline passes first, carrying
    ///   how the user ends the VM's process. The Force Stop stays pending.
    private func awaitForceStop(
        _ stop: VMOutcome, of instance: VMInstance, within seconds: TimeInterval?
    ) async throws {
        if let seconds {
            let ended = await waitForObservedChange(
                until: { instance.activity.pendingForceStop !== stop },
                before: ObservedChangeDeadline(seconds: seconds, clock: clock))
            guard ended else {
                logger.log(
                    .notice,
                    "'\(instance.name, privacy: .public)' was still force stopping \(seconds, privacy: .public)s after the Force Stop"
                )
                throw DeadlinePassed(seconds: seconds, processEnd: instance.processEndInstruction)
            }
        }
        do {
            try await stop.value()
        } catch {
            throw failure(error, verb: .stop, on: instance)
        }
    }

    // MARK: - Open

    /// Brings the VM's display to the front — the detached window for a
    /// pop-out or fullscreen VM, else keyboard focus in the inline display.
    func open(_ selector: VMSelector) throws {
        let instance = try resolve(selector)
        try require(.open, on: instance)
        ActivationRequester.requestActivation()
        surfaceDisplay?(instance)
    }

    // MARK: - Reveal

    /// Brings the VM — or the arrival still writing one — in front of the user
    /// whatever state it is in: its display where ``open(_:)`` would surface
    /// one, else its row in the library.
    ///
    /// Refuses nothing but a selector no VM answers to — what Spotlight's Open
    /// on a found VM needs, where the VM is stopped as often as not.
    ///
    /// The branch is the ``VMCapability/open`` gate rather than a display test
    /// of its own, so a VM whose display is not the right thing to surface
    /// lands on its library row instead, by the same predicate that refuses it
    /// an ``open(_:)``. An arrival has no display, so it always lands there.
    package func reveal(_ selector: VMSelector) throws {
        let instance: VMInstance
        switch try resolveEntry(selector) {
        case .arriving(let arrival):
            ActivationRequester.requestActivation()
            revealInLibrary?(arrival.id)
            return
        case .vm(let found):
            instance = found
        }
        try require(.reveal, on: instance)
        ActivationRequester.requestActivation()
        if capabilities.accepts(.open, on: instance) {
            surfaceDisplay?(instance)
        } else {
            revealInLibrary?(instance.id)
        }
    }

    // MARK: - Show in Finder

    /// Selects the VM's bundle in the Finder.
    ///
    /// A create, clone or import still writing its bundle is no VM yet, so it
    /// refuses.
    func showInFinder(_ selector: VMSelector) throws {
        let instance = try resolve(selector)
        try require(.showInFinder, on: instance)
        revealInFinder?(instance)
    }

    // MARK: - Application

    /// Quits Kernova — the explicit quit every out-of-process door shares,
    /// save-suspending running and paused VMs on the way out.
    ///
    /// Presents nothing and asks nothing: the caller typed the quit, so there
    /// is no consent left to gather.
    ///
    /// Fires the quit from a later main-actor turn, so a transport waiting on
    /// this verb has its answer encoded and handed over before the app starts
    /// going down — a client left reading a socket that simply closed cannot
    /// tell success from a crash.
    func quit() {
        logger.log(.notice, "Quit requested from a command front door")
        guard let requestQuit else {
            logger.log(.fault, "No adapter is wired to take the app down")
            assertionFailure("No adapter is wired to take the app down")
            return
        }
        Task { @MainActor in requestQuit() }
    }

    // MARK: - Storage Disk Lookup

    /// The storage disk `id` refers to, resolving the synthesized main disk
    /// when the VM has no explicit list.
    func storageDisk(id: UUID, on instance: VMInstance) -> StorageDisk? {
        instance.effectiveStorageDisks.first { $0.id == id }
    }
}

/// A stop's or a restart's deadline passed before what it waits for. The verb
/// refuses with ``refusal(vm:verb:)`` once it has done what it does at the
/// expiry, so the refusal reports the VM as the verb leaves it.
private struct DeadlinePassed: Error {
    let seconds: TimeInterval
    /// How the user ends the VM's process, for a Force Stop still waiting on
    /// it.
    let processEnd: VMProcessEndInstruction?

    func refusal(vm: VMSummary, verb: VMVerb) -> CommandError {
        .timedOut(vm: vm, verb: verb, seconds: seconds, processEnd: processEnd)
    }
}
