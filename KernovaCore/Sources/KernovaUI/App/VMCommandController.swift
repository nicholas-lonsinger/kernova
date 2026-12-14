import Cocoa
import KernovaCore

/// One request to perform a ``VMCommand``, and the VM it is about.
///
/// Every surface dispatches one down the responder chain to
/// ``AppDelegate/performVMCommand(_:)``, which hands it to
/// ``VMCommandController``.
struct VMCommandInvocation {
    /// The VM a command acts on.
    enum Subject {
        /// The VM the working window shows, resolved when the command is
        /// validated and again when it is performed.
        case workingWindow
        /// This VM: the surface the invocation comes from is about it, whatever
        /// the working window shows — a sidebar row, a toolbar of one window.
        case vm(VMInstance)
    }

    let command: VMCommand
    let subject: Subject

    /// The invocation `sender` carries: itself, or the one its menu item holds.
    init?(sender: Any?) {
        switch sender {
        case let invocation as VMCommandInvocation:
            self = invocation
        case let item as NSMenuItem:
            guard let invocation = item.representedObject as? VMCommandInvocation else { return nil }
            self = invocation
        default:
            return nil
        }
    }

    init(_ command: VMCommand, _ subject: Subject) {
        self.command = command
        self.subject = subject
    }

    /// Sends the invocation down the responder chain, which ends at the app
    /// delegate.
    @MainActor
    func send() {
        NSApp.sendAction(#selector(AppDelegate.performVMCommand(_:)), to: nil, from: self)
    }
}

/// One entry of a picker submenu: the command it performs and how that command
/// presents.
struct VMCommandMenuEntry: Equatable {
    let command: VMCommand
    let presentation: VMCommandPresentation
}

extension NSMenuItem {
    /// An item that performs `invocation` down the responder chain, showing
    /// `presentation`.
    convenience init(
        invocation: VMCommandInvocation, presentation: VMCommandPresentation, keyEquivalent: String = ""
    ) {
        self.init(
            title: presentation.title, action: #selector(AppDelegate.performVMCommand(_:)),
            keyEquivalent: keyEquivalent)
        target = nil
        representedObject = invocation
        apply(presentation)
    }

    /// Shows `presentation`, writing only what differs from what the item holds.
    func apply(_ presentation: VMCommandPresentation) {
        if title != presentation.title { title = presentation.title }
        if subtitle != presentation.subtitle { subtitle = presentation.subtitle }
        if isHidden != presentation.isHidden { isHidden = presentation.isHidden }
        if let isOn = presentation.isOn { state = isOn ? .on : .off }
        isEnabled = presentation.isEnabled
    }
}

extension VMLibraryViewModel {
    /// How `command` presents on the menu surface for `instance`, for a menu
    /// that offers it.
    func menuPresentation(of command: VMCommand, on instance: VMInstance?) -> VMCommandPresentation {
        guard let presentation = presentation(of: command, on: instance, surface: .menu) else {
            assertionFailure("\(command) is offered on no menu")
            return VMCommandPresentation(title: "", isEnabled: false, isApplicable: false)
        }
        return presentation
    }
}

/// The one owner that validates and performs every VM command the app offers.
///
/// A surface builds its control from ``VMCommand`` and dispatches
/// ``VMCommandInvocation`` nil-target; AppKit ends the chain at the app
/// delegate, which forwards here.
@MainActor
final class VMCommandController {
    private let viewModel: VMLibraryViewModel
    private let windows: AppWindowRegistry

    init(viewModel: VMLibraryViewModel, windows: AppWindowRegistry) {
        self.viewModel = viewModel
        self.windows = windows
    }

    /// The VM `subject` names, or `nil` when the working window shows none.
    func instance(for subject: VMCommandInvocation.Subject) -> VMInstance? {
        instance(for: subject, workingInstance: windows.workingInstance)
    }

    /// ``instance(for:)`` with the working window's VM given.
    private func instance(
        for subject: VMCommandInvocation.Subject, workingInstance: VMInstance?
    ) -> VMInstance? {
        switch subject {
        case .workingWindow: workingInstance
        case .vm(let instance): instance
        }
    }

    // MARK: - Validation

    /// Shows a menu item's command as it presents now, and answers whether it
    /// can be invoked.
    ///
    /// An item carrying no invocation — New, Show Library, Open VMs Folder,
    /// Check Config Files, Quit Completely — is never gated on the selection,
    /// or a selected import still copying would disable the GUI's only
    /// full-quit affordance.
    func validate(_ menuItem: NSMenuItem) -> Bool {
        validate(menuItem, workingInstance: windows.workingInstance)
    }

    /// ``validate(_:)`` with `workingInstance` as the VM the working window
    /// shows.
    func validate(_ menuItem: NSMenuItem, workingInstance: VMInstance?) -> Bool {
        guard let invocation = menuItem.representedObject as? VMCommandInvocation else { return true }
        // Titles apply with no VM too, so no selection strands the last one's.
        let presentation = viewModel.menuPresentation(
            of: invocation.command, on: instance(for: invocation.subject, workingInstance: workingInstance))
        menuItem.apply(presentation)
        return presentation.isEnabled
    }

    // MARK: - Performing

    /// Performs `invocation`'s command on the VM its subject names.
    func perform(_ invocation: VMCommandInvocation) {
        guard let instance = instance(for: invocation.subject) else { return }
        switch invocation.command {
        case .start:
            Task { await viewModel.start(instance) }
        case .startInRecovery:
            viewModel.requestStartInRecovery(instance)
        case .startOrResume:
            if viewModel.capabilities.isAvailable(.resume, on: instance) {
                Task { await viewModel.resume(instance) }
            } else {
                Task { await viewModel.start(instance) }
            }
        case .pause:
            Task { await viewModel.pause(instance) }
        case .resume:
            Task { await viewModel.resume(instance) }
        case .stop:
            // One call for every state the stop slot stands for: the consent a
            // suspended VM's discard needs arrives as the verb's own refusal,
            // which raises the sheet.
            Task { await viewModel.stop(instance) }
        case .restart:
            Task { await viewModel.restart(instance) }
        case .cancelRestart:
            Task { await viewModel.cancelRestart(instance) }
        case .stopAnyway:
            Task { await viewModel.stopAnyway(instance) }
        case .restartAnyway:
            Task { await viewModel.restartAnyway(instance) }
        case .forceStop:
            viewModel.requestForceStop(instance)
        case .forceRestart:
            Task { await viewModel.forceRestart(instance) }
        case .suspend:
            Task { await viewModel.save(instance) }
        case .takeSnapshot:
            viewModel.requestTakeSnapshot(instance)
        case .togglePopOut:
            windows.displayPlacement.togglePopOut(for: instance)
        case .toggleFullscreen:
            windows.displayPlacement.toggleFullscreen(for: instance)
        case .showDisplayWindow:
            // Reopens the window, in its persisted style, if the user closed it
            // while the VM ran headless.
            windows.displayPlacement.showDisplayWindow(for: instance)
        case .toggleSettingsPane:
            guard viewModel.capabilities.isAvailable(.toggleSettingsPane, on: instance) else { return }
            instance.detailPaneMode = instance.detailPaneMode == .settings ? .display : .settings
        case .rename:
            windows.showLibrary(bringToFront: true)
            windows.revealLibrarySidebar()
            viewModel.renameVMInSidebar(instance)
        case .clone:
            viewModel.cloneVM(instance)
        case .cloneAlternate:
            viewModel.cloneVMAsAlternate(instance)
        case .showInFinder:
            viewModel.showVMInFinder(instance)
        case .moveToTrash:
            viewModel.requestDelete(instance)
        case .deleteImmediately:
            viewModel.requestDelete(instance, permanently: true)
        case .copyGuestClipboardToMac:
            instance.copyGuestClipboardToMac()
        case .copyMacClipboardToGuest:
            instance.copyMacClipboardToGuest()
        case .toggleClipboardPassthrough:
            // Turning passthrough off is immediate; turning it on confirms first, on the working window.
            ConsentedSettingWrite(instance: instance, viewModel: viewModel, refresh: {}).write(
                VMConfigurationKeyRegistry.clipboardPassthrough.assigning(
                    !instance.configuration.clipboardPassthroughEnabled),
                confirmingIn: windows.workingWindow)
        case .showGuestAgentStatus:
            windows.showGuestAgentStatus(for: instance)
        case .toggleGuestAgentDisk:
            Task { @MainActor [viewModel] in await viewModel.toggleGuestAgentDisk(on: instance) }
        case .revertToSnapshot(let snapshot):
            viewModel.requestRevert(instance, to: snapshot)
        case .attachUSBAccessory(let registryID, _):
            viewModel.attachUSBAccessory(registryID, to: instance)
        case .detachUSBAccessory(_, let deviceID, _):
            viewModel.detachUSBAccessory(deviceID: deviceID, from: instance)
        }
    }
}
