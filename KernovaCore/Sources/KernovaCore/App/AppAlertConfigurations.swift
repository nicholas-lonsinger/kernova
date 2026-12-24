import Foundation
import KernovaCommandModel
import KernovaLogging

/// The alerts ``AppAlertPresenter`` shows, built from what each is about, each
/// button acting on `viewModel`.
@MainActor
package struct AppAlertConfigurations {
    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "AppAlertPresenter")

    let viewModel: VMLibraryViewModel

    package init(viewModel: VMLibraryViewModel) {
        self.viewModel = viewModel
    }

    /// An alternative the core offered that this alert has no route for — a
    /// live button that would do nothing, which is a programming error the same
    /// way a missing handler is.
    static func reportUnhandledAlternative(
        _ alternative: ConfirmationAlternative, on verb: String
    ) {
        logger.log(
            .fault,
            "No \(verb, privacy: .public) route for alternative '\(alternative.title, privacy: .public)'"
        )
        assertionFailure("No \(verb) route for alternative '\(alternative.title)'")
    }

    /// The cancel confirmation for a create, clone or import, drawn from the
    /// prompt taken when the gesture was made.
    package func cancelPreparingConfig(
        _ prompt: ConfirmationPrompt, _ arrival: VMArrival
    ) -> AlertConfiguration {
        AlertConfiguration(
            confirming: prompt,
            confirm: { [weak viewModel] in viewModel?.cancelArrival(arrival) })
    }

    /// The Cancel Restart confirmation an Ephemeral Mode VM asks, queued
    /// where it could not be asked when it was chosen.
    package func cancelRestartConfig(_ prompt: ConfirmationPrompt, _ vm: VMInstance) -> AlertConfiguration {
        AlertConfiguration(
            confirming: prompt,
            confirm: { [weak viewModel] in viewModel?.cancelRestartConfirmed(vm) })
    }

    /// The revert confirmation.
    package func revertSnapshotConfig(
        _ snapshot: VMSnapshot, _ vm: VMInstance
    ) -> AlertConfiguration {
        AlertConfiguration(
            confirming: Self.revertPrompt(snapshot, on: vm),
            confirm: { [weak viewModel] in
                guard let viewModel else { return }
                Task { await viewModel.revert(vm, to: snapshot) }
            },
            alternative: { [weak viewModel] _ in
                guard let viewModel else { return }
                Task { await viewModel.revert(vm, to: snapshot, takingSnapshotFirst: true) }
            })
    }

    /// The core's revert confirmation, with Take Snapshot, Then Revert beside
    /// it wherever Take Snapshot is admitted: the app chains the two verbs.
    static func revertPrompt(_ snapshot: VMSnapshot, on vm: VMInstance) -> ConfirmationPrompt {
        let prompt = VMCommandCore.revertPrompt(snapshot, on: vm)
        guard vm.snapshotCaptureMode != nil else { return prompt }
        return ConfirmationPrompt(
            kind: prompt.kind, title: prompt.title, message: prompt.message,
            confirmTitle: prompt.confirmTitle, confirmIsDestructive: prompt.confirmIsDestructive,
            dismissTitle: prompt.dismissTitle,
            alternatives: [ConfirmationAlternative(title: "Take Snapshot, Then Revert")])
    }

    /// The delete-snapshot confirmation; for the VM's Ephemeral baseline, one
    /// that also turns Ephemeral Mode off, which the delete then does first.
    package func deleteSnapshotConfig(
        _ snapshot: VMSnapshot, _ vm: VMInstance
    ) -> AlertConfiguration {
        let turningOffEphemeralMode = vm.isEphemeralBaseline(snapshot)
        return AlertConfiguration(
            confirming: turningOffEphemeralMode
                ? Self.deleteEphemeralBaselinePrompt(snapshot, on: vm)
                : VMCommandCore.deleteSnapshotPrompt(snapshot, on: vm),
            confirm: { [weak viewModel] in
                viewModel?.deleteSnapshot(
                    vm, snapshot: snapshot, turningOffEphemeralMode: turningOffEphemeralMode)
            })
    }

    /// The confirmation that turns Ephemeral Mode off and deletes `snapshot`,
    /// the baseline it returns `vm` to.
    static func deleteEphemeralBaselinePrompt(
        _ snapshot: VMSnapshot, on vm: VMInstance
    ) -> ConfirmationPrompt {
        let name = "\u{201C}\(snapshot.name)\u{201D}"
        return ConfirmationPrompt(
            kind: .deleteSnapshot,
            title: "Delete \(name)?",
            message:
                "\(name) is the snapshot Ephemeral Mode returns \u{201C}\(vm.name)\u{201D} to. "
                + "Deleting it turns Ephemeral Mode off for this virtual machine, so later "
                + "power-offs keep their changes. Its saved state and disk copies move to the Trash.",
            confirmTitle: "Delete",
            dismissTitle: "Cancel")
    }

    package func forceStopConfig(_ vm: VMInstance) -> AlertConfiguration {
        AlertConfiguration(
            confirming: VMCommandCore.forceStopPrompt(vm),
            confirm: { [weak viewModel] in
                guard let viewModel else { return }
                Task { await viewModel.forceStop(vm) }
            },
            alternative: { [weak viewModel] alternative in
                guard let viewModel else { return }
                guard alternative.disposition == .graceful else {
                    Self.reportUnhandledAlternative(alternative, on: "force stop")
                    return
                }
                Task { await viewModel.stop(vm) }
            })
    }

    /// An error alert with a button beside OK for each of `steps`.
    package func errorConfig(
        _ raised: RaisedMessage, offering steps: [ErrorAlertStep]
    ) -> AlertConfiguration {
        AlertConfiguration(
            title: raised.title, message: raised.message,
            buttons: [AlertButton("OK", role: .default)] + steps.map { stepButton($0) })
    }

    /// The route alert `request` asks with, a route chosen through `choose`
    /// and walked away from through `dismiss` — as each of its steps' buttons
    /// does before taking its step.
    package func stepRoutesConfig(
        _ request: StepRouteRequest, choose: @escaping (StepRoute) -> Void, dismiss: @escaping () -> Void
    ) -> AlertConfiguration {
        AlertConfiguration(
            offering: request.requirement, titled: request.title, then: request.verbTitle,
            also: request.steps.map { stepButton($0, after: dismiss) }, choose: choose, dismiss: dismiss)
    }

    /// The button that takes `step`, once `first` has run, as the command it
    /// names does: Force Stop… asks through its confirmation, and a paused
    /// guest's Stop opens the stop-paused sheet.
    func stepButton(_ step: ErrorAlertStep, after first: @escaping () -> Void = {}) -> AlertButton {
        let (title, take): (String, @MainActor (VMLibraryViewModel) -> Void) =
            switch step {
            case .openSettings(let destination):
                ("Open Settings", { $0.showSettings(at: destination) })
            case .checkConfigFiles:
                ("Check Config Files\u{2026}", { $0.showConfigCheck() })
            case .forceStop(let vm):
                ("Force Stop\u{2026}", { $0.requestForceStop(vm) })
            case .stop(let vm):
                ("Stop \u{201C}\(vm.name)\u{201D}", { viewModel in Task { await viewModel.stop(vm) } })
            case .resume(let vm):
                ("Resume", { viewModel in Task { await viewModel.resume(vm) } })
            }
        return AlertButton(title) { [weak viewModel] in
            first()
            guard let viewModel else { return }
            take(viewModel)
        }
    }

    package func recoveryBootConfig(_ vm: VMInstance) -> AlertConfiguration {
        AlertConfiguration(
            title: "Start “\(vm.name)” in Recovery Mode?",
            message:
                "The virtual machine will boot into the macOS Recovery environment for this launch only. Restart normally to return to macOS.",
            buttons: [
                AlertButton("Start in Recovery", role: .default) { [weak viewModel] in
                    guard let viewModel else { return }
                    Task { await viewModel.start(vm, bootIntoRecovery: true) }
                },
                AlertButton("Cancel", role: .cancel),
            ])
    }

    /// The Stop a paused VM offers: the guest takes the shutdown request only
    /// awake, so the app resumes it and then stops it, or force stops it.
    package func pausedStopConfig(_ vm: VMInstance) -> AlertConfiguration {
        // Both choices end in a power-off that a Restart waiting on the
        // session does not continue — each cancels it — and an Ephemeral VM's
        // power-off is a revert, so the outcome the mode produces belongs here
        // as much as in the force-stop refusal.
        let ephemeralReturn =
            vm.ephemeralBaselineSnapshot.map {
                " Either way it is ephemeral, so it returns to \u{201C}\($0.name)\u{201D}."
            } ?? ""
        // This alert is the confirmation, so both actions call the view model
        // directly: `requestForceStop` presents its own alert, which would
        // stack on top of this one.
        return AlertConfiguration(
            title: "Stop \u{201C}\(vm.name)\u{201D}?",
            message:
                "\u{201C}\(vm.name)\u{201D} is paused and cannot be shut down directly. Resume it to send a graceful shutdown, or force stop to terminate it immediately, which loses \(StopDisposition.forceLoss).\(ephemeralReturn)",
            buttons: [
                AlertButton("Resume and Stop", role: .default) { [weak viewModel] in
                    guard let viewModel else { return }
                    Task { await viewModel.resumeAndStop(vm) }
                },
                AlertButton("Cancel", role: .cancel),
                AlertButton("Force Stop", role: .destructive) { [weak viewModel] in
                    guard let viewModel else { return }
                    Task { await viewModel.forceStop(vm) }
                },
            ])
    }

    /// The start-failed alert for `failure`, headed as `raised` is.
    package func startFailedAttachmentConfig(
        _ failure: StartFailedAttachment, _ raised: RaisedMessage, _ vm: VMInstance
    ) -> AlertConfiguration {
        // The button names what the recovery does: a resume where the saved
        // state survives the removal, and otherwise a start — a resume's saved
        // state is discarded along with a storage disk or a shared folder.
        //
        // Laid out as ``AlertConfiguration/init(confirming:confirm:alternative:dismiss:)``
        // lays a destructive confirmation out: the action on the trailing edge
        // taking no Return, the dismiss on Escape. The removal edits the
        // configuration and, taking a storage disk or a shared folder from a VM
        // holding one, destroys a saved state — so no keystroke performs it.
        AlertConfiguration(
            title: raised.title,
            message: Self.startFailedAttachmentMessage(
                failure, holdsSavedState: vm.hasSaveFile),
            buttons: [
                AlertButton(
                    Self.startFailedRecoveryResumes(failure, holdsSavedState: vm.hasSaveFile)
                        ? "Remove and Resume" : "Remove and Start",
                    role: .destructive
                ) { [weak viewModel] in
                    guard let viewModel else { return }
                    Task { await viewModel.removeStartFailedAttachmentAndStart(failure, on: vm) }
                },
                AlertButton("Cancel", role: .cancel),
            ])
    }

    /// What the start-failed alert says: what was found, what can be done about
    /// it, and what the removal costs.
    ///
    /// One remedy here is certain, and it is ``StartFailedAttachment/Reason/notWritable``'s:
    /// the builder asks for a writable file or folder only for an entry the VM
    /// may write (`requireWritable: !readOnly`), so marking that entry Read
    /// Only skips the check the bring-up died on. An entry whose bookmark grants
    /// reading alone is Read Only whatever its setting (``StorageDisk/readOnly``),
    /// so none reaches this remedy, whose making the file writable it would not
    /// honor. It is named only while the VM's
    /// settings can be reached — `holdsSavedState` is exactly what closes them
    /// (``VMAdmission/editClasses(settledAt:facts:)``) — because advice nobody in that state
    /// can follow is worse than none. Everything else the file-system reasons
    /// could be is put to the user as a condition to check, for the reason
    /// ``StartFailedAttachment/Reason`` gives.
    ///
    /// ``StartFailedAttachment/Reason/pathIsDirectory``,
    /// ``StartFailedAttachment/Reason/notADirectory``,
    /// ``StartFailedAttachment/Reason/notReadable``,
    /// ``StartFailedAttachment/Reason/attachRefused`` and
    /// ``StartFailedAttachment/Reason/nameRefused`` are offered no remedy at
    /// all: Read Only does not make a folder a disk image or a file a folder,
    /// a share is read whether or not it is Read Only, and nothing here knows
    /// what the framework objected to.
    ///
    /// Every entry this alert is built for is external
    /// (``StartFailedAttachment``), so re-attaching it later is true — but a
    /// folder shared again is named from the folder's name again, so for a
    /// refused name what the alert says is where the name comes from.
    static func startFailedAttachmentMessage(
        _ failure: StartFailedAttachment, holdsSavedState: Bool
    ) -> String {
        let wording = StartFailedWording(failure.kind)
        let item = wording.item
        let remedy: String
        switch failure.reason {
        case .notFound:
            remedy = "If it’s on a disk that isn’t connected, connect it and try again. "
        case .notWritable where !holdsSavedState:
            // The certain one first, named for the control that performs it.
            remedy =
                "Turn on Read Only for it in Settings, under \(wording.settingsSection), "
                + "to start without writing to it. If the \(item) or the disk it’s on is locked or "
                + "read-only, making it writable works too. "
        case .notWritable:
            remedy =
                "If the \(item) or the disk it’s on is locked or read-only, make it writable and "
                + "try again. "
        case .pathIsDirectory, .notADirectory, .notReadable, .attachRefused, .nameRefused:
            remedy = ""
        }
        let again =
            switch failure.reason {
            case .nameRefused:
                ". A shared folder takes its name from the folder’s name, so a folder renamed on "
                    + "this Mac can be shared again in Settings under its new name."
            case .notFound, .pathIsDirectory, .notADirectory, .notReadable, .notWritable, .attachRefused:
                ", and you can \(wording.addAgain) later in Settings."
            }
        // "also" only where something was offered before it.
        let offer = remedy.isEmpty ? "You can remove" : "You can also remove"
        let next =
            startFailedRecoveryResumes(failure, holdsSavedState: holdsSavedState)
            ? "resume" : "start"
        var message =
            "\(failure.message)\n\n\(remedy)\(offer) “\(failure.label)” from this virtual "
            + "machine and \(next) without it — the \(item) itself is not deleted\(again)"
        if holdsSavedState, !startFailedRecoveryResumes(failure, holdsSavedState: holdsSavedState) {
            message +=
                " Removing it also discards this virtual machine's saved state."
        }
        return message
    }

    /// Whether the recovery's removal leaves a saved state for its Start to
    /// restore.
    private static func startFailedRecoveryResumes(
        _ failure: StartFailedAttachment, holdsSavedState: Bool
    ) -> Bool {
        holdsSavedState && StartFailedWording(failure.kind).removalKeepsSavedState
    }

    /// What the start-failed alert says about each kind of entry.
    private struct StartFailedWording {
        /// What the entry is on the host.
        let item: String
        /// How the user puts it back.
        let addAgain: String
        /// The Settings section its Read Only switch lives in.
        let settingsSection: String
        /// Whether a saved state survives its removal, as
        /// ``VMCommandCore/removeStartFailedAttachment(_:attachment:)`` leaves it.
        let removalKeepsSavedState: Bool

        init(_ kind: StartFailedAttachment.Kind) {
            switch kind {
            case .storageDisk:
                (item, addAgain, settingsSection, removalKeepsSavedState) =
                    ("file", "re-attach it", "Storage Disks", false)
            case .removableMedia:
                (item, addAgain, settingsSection, removalKeepsSavedState) =
                    ("file", "re-attach it", "Removable Media", true)
            case .sharedDirectory:
                (item, addAgain, settingsSection, removalKeepsSavedState) =
                    ("folder", "share it again", "Shared Directories", false)
            }
        }
    }

    /// What the user does with the disk just put in front of `vmName`, a
    /// `guestOS` guest, under the title of the alert saying it: open it in
    /// Finder for macOS; run its command in a terminal for Linux.
    package static func installerMountedText(
        _ vmName: String, guestOS: VMGuestOS, purpose: GuestAgentInstallerPurpose,
        delivery: GuestAgentDiskDelivery
    ) -> (title: String, message: String) {
        if guestOS == .linux {
            return linuxInstallerMountedText(vmName)
        }
        let nextStep: String
        switch purpose {
        case .install:
            nextStep = "run install.command to complete setup."
        case .manage:
            nextStep =
                "run install.command to reinstall, or uninstall.command to remove the agent."
        }

        let title: String
        let lead: String
        switch delivery {
        case .usb:
            title = purpose == .install ? "Installer Mounted" : "Guest Agent Disk Attached"
            lead = "The Kernova guest agent disk has been attached to \(vmName) as a USB disk."
        case .virtio:
            // Nothing was attached just now — the disk is there for the whole
            // session, so the alert describes where it already is.
            title = "Guest Agent Disk Attached"
            lead = "The Kernova guest agent disk stays attached to \(vmName) whenever it runs."
        }

        return (
            title,
            "\(lead) Inside the VM, open the “\(BundledGuestAgents.macOSDiskLabel)” disk in Finder and \(nextStep)"
        )
    }

    /// The alert saying `raised`, ``installerMountedText(_:guestOS:purpose:delivery:)``'s
    /// text; a Linux guest's offers its commands, which `copy` puts on the host
    /// pasteboard.
    ///
    /// A Linux install asks what to install before the disk is attached and
    /// gives its command there (``linuxAgentInstallChoiceConfig(_:choice:copy:)``),
    /// so a Linux disk is attached with this alert only to manage the agent.
    package func installerMountedConfig(
        _ raised: RaisedMessage, guestOS: VMGuestOS, copy: @escaping (String) -> Void
    ) -> AlertConfiguration {
        guard guestOS == .linux else { return .acknowledgement(raised) }
        let install = LinuxAgentDisk.installCommand(for: .sessionAgent)
        let uninstall = LinuxAgentDisk.uninstallCommand
        return AlertConfiguration(
            title: raised.title, message: raised.message,
            buttons: [
                AlertButton("Copy Install Command", role: .default) { copy(install) },
                AlertButton("Done", role: .cancel),
                AlertButton("Copy Uninstall Command") { copy(uninstall) },
            ])
    }

    /// The Linux disk's text after a manage attach: the commands that mount
    /// the disk where the desktop has not and install or remove the agent from
    /// it, and the lines that mount it on a guest with no desktop.
    private static func linuxInstallerMountedText(_ vmName: String) -> (title: String, message: String) {
        let lead = "The Kernova guest agent disk has been attached to \(vmName) as a USB disk."
        let install = LinuxAgentDisk.installCommand(for: .sessionAgent)
        let uninstall = LinuxAgentDisk.uninstallCommand
        let headless =
            "A guest with no desktop does not mount the disk. There, mount it and install the system service:\n\n"
            + LinuxAgentDisk.mountAndInstallCommands(for: .both).joined(separator: "\n")
        return (
            "Guest Agent Disk Attached",
            "\(lead) Open a terminal in the guest. To reinstall the agent, run:\n\n\(install)\n\nTo remove it, run:\n\n\(uninstall)\n\nAdding --system to either also installs or removes the system service.\n\n\(headless)"
        )
    }

    /// The question an install on `vm`, a Linux guest, asks before anything is
    /// attached: what to install, read from `choice` when the user answers.
    ///
    /// Attach and Copy Command copies the command that installs the choice and
    /// attaches the disk waiting for those agents; Cancel changes nothing. The
    /// choices and the steps for each are the accessory's to draw
    /// (``linuxAgentInstallSteps(for:)``).
    package func linuxAgentInstallChoiceConfig(
        _ vm: VMInstance, choice: @escaping () -> LinuxAgentInstallChoice, copy: @escaping (String) -> Void
    ) -> AlertConfiguration {
        AlertConfiguration(
            title: "What do you want to install in \u{201C}\(vm.name)\u{201D}?",
            message:
                "Kernova attaches the guest agent disk as a USB disk, and ejects it once each agent you choose connects.",
            buttons: [
                AlertButton("Attach and Copy Command", role: .default) { [weak viewModel] in
                    let chosen = choice()
                    copy(LinuxAgentDisk.installCommand(for: chosen))
                    guard let viewModel else { return }
                    Task { await viewModel.installLinuxGuestAgent(on: vm, choice: chosen) }
                },
                AlertButton("Cancel", role: .cancel),
            ])
    }

    /// What the user runs in the guest to install `choice`: the command for a
    /// guest with a desktop, then the lines for one without.
    package static func linuxAgentInstallSteps(
        for choice: LinuxAgentInstallChoice
    ) -> (precondition: String, command: String, headless: String) {
        (
            LinuxAgentDisk.installCommandPrecondition, LinuxAgentDisk.installCommand(for: choice),
            "A guest with no desktop does not mount the disk. There, run these instead:\n\n"
                + LinuxAgentDisk.mountAndInstallCommands(for: choice).joined(separator: "\n")
        )
    }
}
