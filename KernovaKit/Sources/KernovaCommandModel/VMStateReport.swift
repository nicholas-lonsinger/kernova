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
    /// What the VM's last start, resume or suspend left, or the error
    /// Virtualization stopped its last session with — whatever the VM has
    /// done since — `nil` once the next start, resume, suspend or revert is
    /// under way, other than the return to the Ephemeral baseline that
    /// settles a session's end and the save a quit makes, and once this copy
    /// finds another copy of Kernova holding the VM.
    public let failure: VMFailureReport?
    /// The operation holding the VM — the one a request refused as busy
    /// names — `nil` while none does.
    public let operation: VMHoldingOperation?
    /// The requests someone made that Kernova owes the VM, in the order they
    /// are owed.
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
        case status, failure, operation, owed, session, network, agentStatus, address
    }

    // periphery:ignore - Codable synthesis finds CodingKeys by name
    private typealias CodingKeys = Field

    /// States each fact.
    public init(
        status: VMStatus, failure: VMFailureReport?, operation: VMHoldingOperation?, owed: [VMOwedWork],
        session: VMSessionReport?, network: VMNetworkAttachment?, agentStatus: VMAgentStatus?,
        address: GuestAddressReading
    ) {
        self.status = status
        self.failure = failure
        self.operation = operation
        self.owed = owed
        self.session = session
        self.network = network
        self.agentStatus = agentStatus
        self.address = address
    }

    /// The report of a VM `operation` — a create, clone or import, or its
    /// cancel — is still writing, whose guest's address reads `address`.
    public static func arriving(_ operation: VMHoldingOperation, address: GuestAddressReading) -> VMStateReport {
        VMStateReport(
            status: .preparing, failure: nil, operation: operation, owed: [], session: nil, network: nil,
            agentStatus: nil, address: address)
    }
}

/// A failure Kernova recorded of a VM.
public struct VMFailureReport: Codable, Sendable, Hashable {
    /// What failed.
    public let kind: VMFailureKind
    /// What a person reads for it: the verb by the name of the control that
    /// ran it, such as Start Failed or Install Failed, or Session Ended With
    /// an Error.
    public let title: String
    /// What the user was told of it.
    public let message: String

    /// Every field, by the key the JSON names it with.
    public enum Field: String, CodingKey, CaseIterable, Sendable {
        case kind, title, message
    }

    // periphery:ignore - Codable synthesis finds CodingKeys by name
    private typealias CodingKeys = Field

    /// States what failed, what it is called and what the user was told.
    public init(kind: VMFailureKind, title: String, message: String) {
        self.kind = kind
        self.title = title
        self.message = message
    }
}

/// What failed of a VM.
public enum VMFailureKind: String, Codable, CaseIterable, Sendable {
    /// A Start, its guest setup included.
    case start
    /// A Resume, from memory or from the saved state.
    case resume
    case suspend
    /// Virtualization stopped the VM's session with an error.
    case stoppedWithError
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
    /// A create writing a new VM.
    case creating
    /// A clone writing the copy.
    case creatingClone
    /// An import writing the VM it brings in.
    case importing
    /// A create, clone or import being cancelled.
    case cancelling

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
        case .cloning, .creatingClone: "Cloning"
        case .creating: "Creating"
        case .importing: "Importing"
        case .cancelling: "Cancelling"
        }
    }

    /// What the VM is doing, as it reads after "is" or "is busy" in a
    /// sentence.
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
        case .creating: "being created"
        case .creatingClone: "being created as a clone"
        case .importing: "being imported"
        case .cancelling: "being cancelled"
        }
    }
}

/// A request someone made of a VM that Kernova still owes it: one waiting for
/// nothing to hold the VM, or — a restart — for its session to end. Work
/// Kernova owes on its own account (the Ephemeral baseline revert, the sleep
/// pause and wake resume, a media update, a paired accessory's attach) is
/// how it carries out what was asked, not a request, and is not reported.
public enum VMOwedWork: String, Codable, CaseIterable, Sendable {
    /// A Start, waiting for the VM to be free.
    case start
    /// A Resume, waiting out the return to the Ephemeral baseline.
    case resume
    /// A Restart's boot, owed to the live session's end.
    case restart
    /// A snapshot, waiting out the return to the Ephemeral baseline.
    case takeSnapshot
    /// A clone, waiting out the return to the Ephemeral baseline.
    case clone

    /// What a person reads for it.
    public var displayName: String {
        switch self {
        case .start: "Start Requested"
        case .resume: "Resume Requested"
        case .restart: "Restart Requested"
        case .takeSnapshot: "Snapshot Requested"
        case .clone: "Clone Requested"
        }
    }
}

/// The session in memory: a `VZVirtualMachine` Kernova built, whether or not
/// its guest has executed.
public struct VMSessionReport: Codable, Sendable, Hashable {
    /// The session's identity: two reads naming one are of the same boot.
    public let id: UUID
    /// What the session's guest is doing, as the call that last ran it
    /// reported it; `nil` until one has returned — while a start's call is
    /// under way, and for the whole of the macOS installer's run, whose call
    /// returns only once the install has ended.
    public let guest: VMGuestState?
    /// The stop in flight on the session, `nil` while none is.
    public let pendingStop: VMPendingStop?
    /// Whether a graceful shutdown request is being sent to the guest.
    public let shutdownRequestInFlight: Bool

    /// Every field, by the key the JSON names it with.
    public enum Field: String, CodingKey, CaseIterable, Sendable {
        case id, guest, pendingStop, shutdownRequestInFlight
    }

    // periphery:ignore - Codable synthesis finds CodingKeys by name
    private typealias CodingKeys = Field

    /// States the session's facts.
    public init(id: UUID, guest: VMGuestState?, pendingStop: VMPendingStop?, shutdownRequestInFlight: Bool) {
        self.id = id
        self.guest = guest
        self.pendingStop = pendingStop
        self.shutdownRequestInFlight = shutdownRequestInFlight
    }
}

/// What a session's guest is doing, as the platform reported it.
public enum VMGuestState: String, Codable, CaseIterable, Sendable {
    case executing
    /// Paused with its memory held live — by Pause, the Mac's sleep, or an
    /// operation writing its state.
    case paused
}

/// A stop in flight on a session, which ends it.
public enum VMPendingStop: String, Codable, CaseIterable, Sendable {
    /// A Force Stop someone asked for.
    case forceStop
    /// The operation holding the session ending it itself — a revert's
    /// teardown, the installer's own stop.
    case byOperation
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
