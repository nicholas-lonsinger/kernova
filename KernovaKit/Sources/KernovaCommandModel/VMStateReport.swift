import Foundation

/// A VM's state as Kernova reports it: the one value every surface that shows
/// or reports a VM reads — the app's own views, `kernova info` and `list`,
/// AppleScript and Shortcuts — each fact once, as data.
///
/// The app builds it by one function from what it holds: the VM's stored
/// lifecycle, what its live session's network device and agents last
/// reported, the guest address Kernova has seen, and whether another copy of
/// Kernova holds it. How a surface words it is ``presentation(networkNotice:)``.
public struct VMStateReport: Codable, Sendable, Hashable {
    /// What the VM is.
    public let status: VMStatus
    /// The message of the failure the VM rests in, `nil` unless ``status`` is
    /// ``VMStatus/failed``.
    public let failureMessage: String?
    /// The operation holding the VM — the one a request refused as busy
    /// names — `nil` while none does.
    public let operation: VMHoldingOperation?
    /// The work Kernova owes the VM, in the order it is owed.
    public let owed: [VMOwedWork]
    /// The session in memory, `nil` while none is.
    public let session: VMSessionReport?
    /// The live network device as its attachment last reported it, `nil`
    /// with no session, no network device, or no report yet.
    public let network: VMNetworkAttachment?
    /// How the guest agents stand this session, `nil` while Kernova reaches
    /// no agent in the VM: while it is stopped or suspended, or runs macOS
    /// Recovery and no agent has connected.
    public let agentStatus: VMAgentStatus?
    /// The guest's address, or why Kernova states none.
    public let address: GuestAddressReading

    /// Every field, by the key the JSON names it with: what a surface switches
    /// over, with no `default:`, to show each field or say why it doesn't.
    public enum Field: String, CodingKey, CaseIterable, Sendable {
        case status, failureMessage, operation, owed, session, network, agentStatus, address
    }

    private typealias CodingKeys = Field

    /// States each fact.
    public init(
        status: VMStatus, failureMessage: String?, operation: VMHoldingOperation?, owed: [VMOwedWork],
        session: VMSessionReport?, network: VMNetworkAttachment?, agentStatus: VMAgentStatus?,
        address: GuestAddressReading
    ) {
        self.status = status
        self.failureMessage = failureMessage
        self.operation = operation
        self.owed = owed
        self.session = session
        self.network = network
        self.agentStatus = agentStatus
        self.address = address
    }

    /// The report of a VM a create, clone or import is still writing, whose
    /// guest's address reads `address`.
    public static func preparing(address: GuestAddressReading) -> VMStateReport {
        VMStateReport(
            status: .preparing, failureMessage: nil, operation: nil, owed: [], session: nil, network: nil,
            agentStatus: nil, address: address)
    }
}

/// The operation holding a VM, as every surface names it.
///
/// A Force Stop in flight on the session names the VM's operation whatever
/// operation it lands under, as admission decides against it.
public enum VMHoldingOperation: String, Codable, CaseIterable, Sendable {
    case starting
    case restoringSavedState
    case installingMacOS
    case downloadingInstallerImage
    case revertingToSnapshot
    /// Ephemeral Mode's return to its baseline snapshot.
    case revertingToBaseline
    case pausing
    case resuming
    case suspending
    case takingSnapshot
    case deletingSnapshot
    case attachingUSBAccessory
    case detachingUSBAccessory
    case updatingRemovableMedia
    case forceStopping
    case discardingSavedState
    case deleting
    case creatingStorageDisk
    case removingStorageDisk
    case creatingRemovableDisk
    case cloning

    /// What a person reads for it.
    public var displayName: String {
        switch self {
        case .starting: "Starting"
        case .restoringSavedState: "Restoring"
        case .installingMacOS: "Installing macOS"
        case .downloadingInstallerImage: "Downloading Installer Image"
        case .revertingToSnapshot: "Reverting to Snapshot"
        case .revertingToBaseline: "Reverting to Baseline"
        case .pausing: "Pausing"
        case .resuming: "Resuming"
        case .suspending: "Suspending"
        case .takingSnapshot: "Taking Snapshot"
        case .deletingSnapshot: "Deleting Snapshot"
        case .attachingUSBAccessory: "Attaching USB Accessory"
        case .detachingUSBAccessory: "Detaching USB Accessory"
        case .updatingRemovableMedia: "Updating Removable Media"
        case .forceStopping: "Force Stopping"
        case .discardingSavedState: "Discarding Saved State"
        case .deleting: "Deleting"
        case .creatingStorageDisk: "Creating Storage Disk"
        case .removingStorageDisk: "Removing Storage Disk"
        case .creatingRemovableDisk: "Creating Removable Disk"
        case .cloning: "Cloning"
        }
    }

    /// What the VM is doing, as it reads after "is busy" in a sentence.
    public var phrase: String {
        switch self {
        case .starting: "starting"
        case .restoringSavedState: "restoring its saved state"
        case .installingMacOS: "installing macOS"
        case .downloadingInstallerImage: "downloading its installer image"
        case .revertingToSnapshot: "reverting to a snapshot"
        case .revertingToBaseline: "reverting to its baseline"
        case .pausing: "pausing"
        case .resuming: "resuming"
        case .suspending: "suspending"
        case .takingSnapshot: "taking a snapshot"
        case .deletingSnapshot: "deleting a snapshot"
        case .attachingUSBAccessory: "attaching a USB accessory"
        case .detachingUSBAccessory: "detaching a USB accessory"
        case .updatingRemovableMedia: "updating its removable media"
        case .forceStopping: "force stopping"
        case .discardingSavedState: "discarding its saved state"
        case .deleting: "being deleted"
        case .creatingStorageDisk: "creating a storage disk"
        case .removingStorageDisk: "removing a storage disk"
        case .creatingRemovableDisk: "creating a removable disk"
        case .cloning: "being cloned"
        }
    }
}

/// Work Kernova owes a VM, which runs once nothing holds it — or, for a
/// restart, once its session ends.
public enum VMOwedWork: String, Codable, CaseIterable, Sendable {
    /// A Start someone asked for.
    case start
    /// A Resume someone asked for, waiting out the return to the Ephemeral
    /// baseline.
    case resume
    /// A Restart's boot, owed to the live session's end.
    case restart
    /// The return to the Ephemeral Mode baseline a session's end owes.
    case baselineRevert
    /// The pause before the Mac sleeps.
    case pauseForSleep
    /// The resume after the Mac wakes of a guest its sleep paused.
    case resumeAfterWake
    /// The removable-media update an edit owes a live session.
    case removableMediaUpdate
    /// A remembered USB accessory's automatic attach.
    case usbAccessoryAttach
    /// Another request, waiting out the return to the Ephemeral baseline.
    case request

    /// What a person reads for it.
    public var displayName: String {
        switch self {
        case .start: "Start Requested"
        case .resume: "Resume Requested"
        case .restart: "Restart Requested"
        case .baselineRevert: "Baseline Revert Pending"
        case .pauseForSleep: "Sleep Pause Pending"
        case .resumeAfterWake: "Wake Resume Pending"
        case .removableMediaUpdate: "Removable Media Update Pending"
        case .usbAccessoryAttach: "USB Accessory Attach Pending"
        case .request: "Request Pending"
        }
    }
}

/// The session in memory: a `VZVirtualMachine` Kernova built, whether or not
/// its guest has executed.
public struct VMSessionReport: Codable, Sendable, Hashable {
    /// The session's identity: two reads naming one are of the same boot.
    public let id: UUID
    /// What the session's guest is doing.
    public let guest: VMGuestState
    /// The stop in flight on the session, `nil` while none is.
    public let pendingStop: VMPendingStop?
    /// Whether a graceful shutdown request is being sent to the guest.
    public let shutdownRequestInFlight: Bool

    /// Every field, by the key the JSON names it with.
    public enum Field: String, CodingKey, CaseIterable, Sendable {
        case id, guest, pendingStop, shutdownRequestInFlight
    }

    private typealias CodingKeys = Field

    /// States the session's facts.
    public init(id: UUID, guest: VMGuestState, pendingStop: VMPendingStop?, shutdownRequestInFlight: Bool) {
        self.id = id
        self.guest = guest
        self.pendingStop = pendingStop
        self.shutdownRequestInFlight = shutdownRequestInFlight
    }
}

/// What a session's guest is doing, as the platform reported it.
public enum VMGuestState: String, Codable, CaseIterable, Sendable {
    /// The session is built and its guest has not executed yet.
    case notStarted
    case executing
    /// Paused with its memory held live — by Pause, the Mac's sleep, or an
    /// operation writing its state.
    case paused

    /// What a person reads for it.
    public var displayName: String {
        switch self {
        case .notStarted: "Not Started"
        case .executing: "Executing"
        case .paused: "Paused"
        }
    }
}

/// A stop in flight on a session, which ends it.
public enum VMPendingStop: String, Codable, CaseIterable, Sendable {
    /// A Force Stop someone asked for.
    case forceStop
    /// The operation holding the session ending it itself — a revert's
    /// teardown, the installer's own stop.
    case byOperation

    /// What a person reads for it.
    public var displayName: String {
        switch self {
        case .forceStop: "Force Stop"
        case .byOperation: "Operation\u{2019}s Stop"
        }
    }
}

/// A live network device as its attachment last reported it.
public enum VMNetworkAttachment: String, Codable, CaseIterable, Sendable {
    /// On the network the VM's settings choose.
    case attached
    /// A Bridged VM on its own NAT network, its interface unavailable.
    case bridgedFallback
    /// On no network, with no attempt of Kernova's scheduled.
    case detached
    /// On no network, with an attempt of Kernova's scheduled.
    case detachedRetrying

    /// Whether the device is on the network the user chose.
    public var isOnChosenNetwork: Bool { self == .attached }

    /// What a person reads for it.
    public var displayName: String {
        switch self {
        case .attached: "Connected"
        case .bridgedFallback: "On Its Own NAT Network"
        case .detached: "Not Connected"
        case .detachedRetrying: "Not Connected, Trying Again"
        }
    }
}
