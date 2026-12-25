import Foundation
import KernovaCommandModel

/// What Kernova was doing, for the user or on its own, when a failure stopped
/// it: the heading of the alert that reports the failure.
///
/// The caller names it, being the one place that knows what it was doing and
/// to what; the error says why, in the alert's message.
package struct FailedAction: Sendable {
    /// "Couldn’t" and the action in title case, naming what it acts on.
    package let heading: String
    /// Whether this is a VM's start, named by its start control: Start,
    /// Install or Download. A failure of one waiting for a window to show it
    /// is counted as a VM that didn't start.
    package let isStart: Bool

    private init(_ action: String, isStart: Bool = false) {
        heading = "Couldn\u{2019}t \(action)"
        self.isStart = isStart
    }

    /// The heading of the alert reporting `error`, which this action ended
    /// with: the error's own where the action ran and ended in something
    /// other than its failure — a shutdown the guest didn't carry out, a
    /// removal that kept files — a resume's where a revert landed and its
    /// resume failed, and this action's otherwise.
    package func heading(reporting error: any Error) -> String {
        switch error as? CommandError {
        case .shutdownNotCarriedOut(let failure)?: failure.heading
        case .filesKept(let kept)?: kept.title
        case .revertNotResumed(let vm, _)?: Self.resume(named: vm.name).heading
        default: heading
        }
    }
}

@MainActor
extension FailedAction {
    // MARK: - Application

    nonisolated static let quit = Self("Quit Kernova")

    // MARK: - Lifecycle

    /// A start of `instance`, named by the operation its start control
    /// performs: Start, Install or Download.
    static func start(_ instance: VMInstance) -> Self {
        Self("\(instance.startAction.operationName) \(quoted(instance.name))", isStart: true)
    }

    static func resume(_ instance: VMInstance) -> Self { resume(named: instance.name) }

    /// A resume of the VM named `vm`.
    nonisolated static func resume(named vm: String) -> Self { Self("Resume \(quoted(vm))") }

    static func stop(_ instance: VMInstance) -> Self { Self("Stop \(quoted(instance.name))") }

    static func restart(_ instance: VMInstance) -> Self { Self("Restart \(quoted(instance.name))") }

    static func cancelRestart(_ instance: VMInstance) -> Self {
        Self("Cancel the Restart of \(quoted(instance.name))")
    }

    static func reconnectNetwork(_ instance: VMInstance) -> Self {
        Self("Reconnect the Network of \(quoted(instance.name))")
    }

    static func pause(_ instance: VMInstance) -> Self { Self("Pause \(quoted(instance.name))") }

    static func suspend(_ instance: VMInstance) -> Self { Self("Suspend \(quoted(instance.name))") }

    static func cancelSetup(_ instance: VMInstance) -> Self {
        Self("Cancel the Setup of \(quoted(instance.name))")
    }

    /// A `kernova:` link's open of the VM it names as `vm`.
    static func open(_ vm: String) -> Self { Self("Open \(quoted(vm))") }

    /// A `kernova:` link's reveal of the VM it names as `vm`.
    static func reveal(_ vm: String) -> Self { Self("Show \(quoted(vm))") }

    /// A `kernova:` link that names nothing Kernova does.
    nonisolated static let openLink = Self("Open the Link")

    // MARK: - Snapshots

    static func takeSnapshot(of instance: VMInstance) -> Self {
        Self("Take a Snapshot of \(quoted(instance.name))")
    }

    static func revert(_ instance: VMInstance, to snapshot: String) -> Self {
        Self("Revert \(quoted(instance.name)) to \(quoted(snapshot))")
    }

    static func deleteSnapshot(_ snapshot: String) -> Self { Self("Delete the Snapshot \(quoted(snapshot))") }

    static func changeSnapshot(_ snapshot: String) -> Self { Self("Change the Snapshot \(quoted(snapshot))") }

    // MARK: - Library

    /// The write of `arrival`, named by what it was asked for: the VM a
    /// create names, the VM a clone copies, the bundle an import copies.
    static func arrival(_ arrival: VMArrival) -> Self {
        switch arrival.kind {
        case .creating: Self("Create \(quoted(arrival.name))")
        case .cloning: Self("Clone \(quoted(arrival.source?.label ?? arrival.name))")
        case .importing:
            Self("Import \(quoted(arrival.source?.bundleURL.lastPathComponent ?? arrival.name))")
        }
    }

    /// An import of the bundle at `bundleURL`, named by its file.
    nonisolated static func importBundle(at bundleURL: URL) -> Self {
        Self("Import \(quoted(bundleURL.lastPathComponent))")
    }

    static func clone(_ instance: VMInstance) -> Self { Self("Clone \(quoted(instance.name))") }

    static func cancelArrival(_ arrival: VMArrival) -> Self {
        Self("Cancel the \(arrival.kind.displayNoun) of \(quoted(arrival.name))")
    }

    /// A delete of what the library lists as `name`: to the Trash, or
    /// `permanently`.
    nonisolated static func delete(_ name: String, permanently: Bool) -> Self {
        permanently ? Self("Delete \(quoted(name))") : Self("Move \(quoted(name)) to the Trash")
    }

    static func showInFinder(_ instance: VMInstance) -> Self { Self("Show \(quoted(instance.name)) in Finder") }

    nonisolated static let readLibrary = Self("Read the VMs Folder")

    /// An addition of what an import put in the library to the folder it was
    /// dropped on.
    nonisolated static let addToFolder = Self("Add to the Folder")

    /// `action` taken on every VM in the group named `group`.
    nonisolated static func groupAction(_ action: VMGroupAction, in group: String) -> Self {
        let verb =
            switch action {
            case .start: "Start"
            case .suspend: "Suspend"
            case .stop: "Stop"
            case .restart: "Restart"
            }
        return Self("\(verb) Every VM in \(quoted(group))")
    }

    nonisolated static let pauseForSleep = Self("Pause Every VM Before Sleep")

    nonisolated static let resumeAfterWake = Self("Resume Every VM After Wake")

    // MARK: - Settings

    /// An edit of `instance`'s settings, its attachments' included.
    static func changeSettings(of instance: VMInstance) -> Self {
        Self("Change \(quoted(instance.name))\u{2019}s Settings")
    }

    /// The write of a settings change to the bundle of the VM named `vm`.
    nonisolated static func saveSettings(of vm: String) -> Self {
        Self("Save \(quoted(vm))\u{2019}s Settings")
    }

    static func createDisk(for instance: VMInstance) -> Self {
        Self("Create a Disk for \(quoted(instance.name))")
    }

    static func removeAttachment(_ label: String, from instance: VMInstance) -> Self {
        Self("Remove \(quoted(label)) from \(quoted(instance.name))")
    }

    static func attachGuestAgentMedia(to instance: VMInstance) -> Self {
        Self("Attach the Guest Agent Media to \(quoted(instance.name))")
    }

    static func ejectGuestAgentMedia(from instance: VMInstance) -> Self {
        Self("Eject the Guest Agent Media from \(quoted(instance.name))")
    }

    static func attachUSBAccessory(to instance: VMInstance) -> Self {
        Self("Attach the USB Accessory to \(quoted(instance.name))")
    }

    static func detachUSBAccessory(from instance: VMInstance) -> Self {
        Self("Detach the USB Accessory from \(quoted(instance.name))")
    }
}

/// `name` in curly quotes, as a heading names what it acts on.
private func quoted(_ name: String) -> String { "\u{201C}\(name)\u{201D}" }
