import AppIntents
import Foundation
import KernovaCommandModel

// The pickers a Virtual Machine's and a Guest Agent's closed-set properties are
// shown and found by. Each mirrors a library type for the reason
// ``VMStopMethod`` states, its `init(_:)` exhaustive over that type, and titles
// each case in the words the app gives that value. Those words are spelled out
// again here because the metadata processor takes only a string literal as a
// case's title: one read from the library type fails the build with
// "Unsupported value for interpolated string segment: runtimeValue" (Xcode
// 27B52).

/// A VM's ``VMStatus``, titled as ``VMStatus/displayName`` reads it.
enum VMState: String, AppEnum {
    case stopped
    case initialBoot
    case suspended
    case running
    case paused
    case heldByAnotherCopy
    case preparing

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "State")

    static let caseDisplayRepresentations: [VMState: DisplayRepresentation] = [
        .stopped: "Stopped",
        .initialBoot: "Initial Boot",
        .suspended: "Suspended",
        .running: "Running",
        .paused: "Paused",
        .heldByAnotherCopy: "In use by another copy of Kernova",
        .preparing: "Preparing",
    ]

    /// The status this case names.
    var status: VMStatus {
        switch self {
        case .stopped: .stopped
        case .initialBoot: .initialBoot
        case .suspended: .suspended
        case .running: .running
        case .paused: .paused
        case .heldByAnotherCopy: .heldByAnotherCopy
        case .preparing: .preparing
        }
    }

    /// The case naming `status`.
    init(_ status: VMStatus) {
        self =
            switch status {
            case .stopped: .stopped
            case .initialBoot: .initialBoot
            case .suspended: .suspended
            case .running: .running
            case .paused: .paused
            case .heldByAnotherCopy: .heldByAnotherCopy
            case .preparing: .preparing
            }
    }
}

/// What a VM's recorded failure is of, titled as ``VMFailureKind/displayName``
/// reads it.
enum VMFailureKindOption: String, AppEnum {
    case start
    case resume
    case suspend
    case stoppedWithError

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Failure")

    static let caseDisplayRepresentations: [VMFailureKindOption: DisplayRepresentation] = [
        .start: "Start Failed",
        .resume: "Resume Failed",
        .suspend: "Suspend Failed",
        .stoppedWithError: "Stopped With an Error",
    ]

    /// The case naming `kind`.
    init(_ kind: VMFailureKind) {
        self =
            switch kind {
            case .start: .start
            case .resume: .resume
            case .suspend: .suspend
            case .stoppedWithError: .stoppedWithError
            }
    }
}

/// The ``VMHoldingOperation`` holding a VM, titled as
/// ``VMHoldingOperation/displayName`` reads it.
enum VMOperationOption: String, AppEnum {
    case starting
    case restoringSavedState
    case installingMacOS
    case downloadingInstallerImage
    case revertingToSnapshot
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
    case creating
    case creatingClone
    case importing
    case cancelling

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Operation")

    static let caseDisplayRepresentations: [VMOperationOption: DisplayRepresentation] = [
        .starting: "Starting",
        .restoringSavedState: "Restoring",
        .installingMacOS: "Installing macOS",
        .downloadingInstallerImage: "Downloading Installer Image",
        .revertingToSnapshot: "Reverting to Snapshot",
        .revertingToBaseline: "Reverting to Baseline",
        .pausing: "Pausing",
        .resuming: "Resuming",
        .suspending: "Suspending",
        .takingSnapshot: "Taking Snapshot",
        .deletingSnapshot: "Deleting Snapshot",
        .attachingUSBAccessory: "Attaching USB Accessory",
        .detachingUSBAccessory: "Detaching USB Accessory",
        .updatingRemovableMedia: "Updating Removable Media",
        .forceStopping: "Force Stopping",
        .discardingSavedState: "Discarding Saved State",
        .deleting: "Deleting",
        .creatingStorageDisk: "Creating Storage Disk",
        .removingStorageDisk: "Removing Storage Disk",
        .creatingRemovableDisk: "Creating Removable Disk",
        .cloning: "Cloning",
        .creating: "Creating",
        .creatingClone: "Cloning",
        .importing: "Importing",
        .cancelling: "Cancelling",
    ]

    /// The case naming `operation`.
    init(_ operation: VMHoldingOperation) {
        self =
            switch operation {
            case .starting: .starting
            case .restoringSavedState: .restoringSavedState
            case .installingMacOS: .installingMacOS
            case .downloadingInstallerImage: .downloadingInstallerImage
            case .revertingToSnapshot: .revertingToSnapshot
            case .revertingToBaseline: .revertingToBaseline
            case .pausing: .pausing
            case .resuming: .resuming
            case .suspending: .suspending
            case .takingSnapshot: .takingSnapshot
            case .deletingSnapshot: .deletingSnapshot
            case .attachingUSBAccessory: .attachingUSBAccessory
            case .detachingUSBAccessory: .detachingUSBAccessory
            case .updatingRemovableMedia: .updatingRemovableMedia
            case .forceStopping: .forceStopping
            case .discardingSavedState: .discardingSavedState
            case .deleting: .deleting
            case .creatingStorageDisk: .creatingStorageDisk
            case .removingStorageDisk: .removingStorageDisk
            case .creatingRemovableDisk: .creatingRemovableDisk
            case .cloning: .cloning
            case .creating: .creating
            case .creatingClone: .creatingClone
            case .importing: .importing
            case .cancelling: .cancelling
            }
    }
}

/// One request Kernova owes a VM, a ``VMOwedWork``, titled as ``VMOwedWork/displayName``
/// reads it.
enum VMOwedWorkOption: String, AppEnum {
    case start
    case resume
    case restart
    case takeSnapshot
    case clone

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Owed Work")

    static let caseDisplayRepresentations: [VMOwedWorkOption: DisplayRepresentation] = [
        .start: "Start Requested",
        .resume: "Resume Requested",
        .restart: "Restart Requested",
        .takeSnapshot: "Snapshot Requested",
        .clone: "Clone Requested",
    ]

    /// The case naming `work`.
    init(_ work: VMOwedWork) {
        self =
            switch work {
            case .start: .start
            case .resume: .resume
            case .restart: .restart
            case .takeSnapshot: .takeSnapshot
            case .clone: .clone
            }
    }
}

/// What a VM's session's guest is doing, its ``VMGuestState``.
enum VMGuestStateOption: String, AppEnum {
    case executing
    case paused

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Guest State")

    static let caseDisplayRepresentations: [VMGuestStateOption: DisplayRepresentation] = [
        .executing: "Executing",
        .paused: "Paused",
    ]

    /// The case naming `guest`.
    init(_ guest: VMGuestState) {
        self =
            switch guest {
            case .executing: .executing
            case .paused: .paused
            }
    }
}

/// The ``VMPendingStop`` in flight on a VM's session.
enum VMPendingStopOption: String, AppEnum {
    case forceStop
    case byOperation

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Pending Stop")

    static let caseDisplayRepresentations: [VMPendingStopOption: DisplayRepresentation] = [
        .forceStop: "Force Stop",
        .byOperation: "Operation’s Stop",
    ]

    /// The case naming `stop`.
    init(_ stop: VMPendingStop) {
        self =
            switch stop {
            case .forceStop: .forceStop
            case .byOperation: .byOperation
            }
    }
}

/// A VM's live ``VMNetworkAttachment``.
enum VMNetworkAttachmentOption: String, AppEnum {
    case attached
    case bridgedFallback
    case detached
    case detachedRetrying

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Network Attachment")

    static let caseDisplayRepresentations: [VMNetworkAttachmentOption: DisplayRepresentation] = [
        .attached: "Connected",
        .bridgedFallback: "On Its Own NAT Network",
        .detached: "Not Connected",
        .detachedRetrying: "Not Connected, Trying Again",
    ]

    /// The case naming `attachment`.
    init(_ attachment: VMNetworkAttachment) {
        self =
            switch attachment {
            case .attached: .attached
            case .bridgedFallback: .bridgedFallback
            case .detached: .detached
            case .detachedRetrying: .detachedRetrying
            }
    }
}

/// A VM's ``VMAgentStatus``, named as a value of Guest Agent Status:
/// ``VMAgentStatus/title`` without the subject the property's name gives.
enum VMGuestAgentStatus: String, AppEnum {
    case waiting
    case current
    case connected
    case outdated
    case reinstallNeeded
    case updating
    case disconnected

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Guest Agent Status")

    static let caseDisplayRepresentations: [VMGuestAgentStatus: DisplayRepresentation] = [
        .waiting: "No Agent Connected",
        .current: "Up to Date",
        .connected: "Connected",
        .outdated: "Update Available",
        .reinstallNeeded: "Can’t Update in Place",
        .updating: "Updating",
        .disconnected: "Disconnected",
    ]

    /// The case naming `status`.
    init(_ status: VMAgentStatus) {
        self =
            switch status {
            case .waiting: .waiting
            case .agent(.current): .current
            case .agent(.connected): .connected
            case .agent(.outdated): .outdated
            case .agent(.reinstallNeeded): .reinstallNeeded
            case .agent(.updating): .updating
            case .agent(.disconnected): .disconnected
            }
    }
}

/// One guest agent's ``VMAgentLineStatus``, named as a value of Agent Status:
/// ``VMAgentLineStatus/title`` without the subject the property's name gives.
enum VMGuestAgentLineStatus: String, AppEnum {
    case current
    case connected
    case outdated
    case reinstallNeeded
    case updating
    case disconnected

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Agent Status")

    static let caseDisplayRepresentations: [VMGuestAgentLineStatus: DisplayRepresentation] = [
        .current: "Up to Date",
        .connected: "Connected",
        .outdated: "Update Available",
        .reinstallNeeded: "Can’t Update in Place",
        .updating: "Updating",
        .disconnected: "Disconnected",
    ]

    /// The status this case names.
    var lineStatus: VMAgentLineStatus {
        switch self {
        case .current: .current
        case .connected: .connected
        case .outdated: .outdated
        case .reinstallNeeded: .reinstallNeeded
        case .updating: .updating
        case .disconnected: .disconnected
        }
    }

    /// The case naming `status`.
    init(_ status: VMAgentLineStatus) {
        self =
            switch status {
            case .current: .current
            case .connected: .connected
            case .outdated: .outdated
            case .reinstallNeeded: .reinstallNeeded
            case .updating: .updating
            case .disconnected: .disconnected
            }
    }
}

/// Which of a guest's agents one is, its ``VMAgentRole``, titled as
/// ``VMAgentRole/title(user:)`` reads it for an agent that names no user.
enum VMGuestAgentRole: String, AppEnum {
    case session
    case system

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Guest Agent Role")

    static let caseDisplayRepresentations: [VMGuestAgentRole: DisplayRepresentation] = [
        .session: "Session agent",
        .system: "System service",
    ]

    /// The role this case names.
    var agentRole: VMAgentRole {
        switch self {
        case .session: .session
        case .system: .system
        }
    }

    /// The case naming `role`.
    init(_ role: VMAgentRole) {
        self =
            switch role {
            case .session: .session
            case .system: .system
            }
    }
}

/// A VM's ``VMStateBucket``, titled as ``VMStateBucket/displayName`` reads it.
enum VMStateGroup: String, AppEnum {
    case running
    case suspended
    case stopped
    case heldByAnotherCopy
    case preparing

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "State Group")

    static let caseDisplayRepresentations: [VMStateGroup: DisplayRepresentation] = [
        .running: "Running",
        .suspended: "Suspended",
        .stopped: "Stopped",
        .heldByAnotherCopy: "In use by another copy of Kernova",
        .preparing: "Preparing",
    ]

    /// The bucket this case names.
    var bucket: VMStateBucket {
        switch self {
        case .running: .running
        case .suspended: .suspended
        case .stopped: .stopped
        case .heldByAnotherCopy: .heldByAnotherCopy
        case .preparing: .preparing
        }
    }

    /// The case naming `bucket`.
    init(_ bucket: VMStateBucket) {
        self =
            switch bucket {
            case .running: .running
            case .suspended: .suspended
            case .stopped: .stopped
            case .heldByAnotherCopy: .heldByAnotherCopy
            case .preparing: .preparing
            }
    }
}

/// A VM's ``VMGuestOS``, titled as ``VMGuestOS/displayName`` reads it.
enum VMGuestOperatingSystem: String, AppEnum {
    case macOS
    case linux

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Guest Operating System")

    static let caseDisplayRepresentations: [VMGuestOperatingSystem: DisplayRepresentation] = [
        .macOS: "macOS",
        .linux: "Linux",
    ]

    /// The guest this case names.
    var os: VMGuestOS {
        switch self {
        case .macOS: .macOS
        case .linux: .linux
        }
    }

    /// The case naming `os`.
    init(_ os: VMGuestOS) {
        self =
            switch os {
            case .macOS: .macOS
            case .linux: .linux
            }
    }
}

/// A VM's ``VMNetworkMode``, titled as ``VMNetworkMode/title`` reads it.
enum VMNetworkModeOption: String, AppEnum {
    case nat
    case bridged
    case hostOnly

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Network Mode")

    static let caseDisplayRepresentations: [VMNetworkModeOption: DisplayRepresentation] = [
        .nat: "NAT",
        .bridged: "Bridged",
        .hostOnly: "Host Only",
    ]

    /// The case naming `mode`.
    init(_ mode: VMNetworkMode) {
        self =
            switch mode {
            case .nat: .nat
            case .bridged: .bridged
            case .hostOnly: .hostOnly
            }
    }
}

/// A VM's ``VMGuestAgentBucket``, titled as ``VMGuestAgentBucket/displayName``
/// reads it.
enum VMGuestAgentVersion: String, AppEnum {
    case upToDate
    case olderVersion
    case neverConnected

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Guest Agent Version")

    static let caseDisplayRepresentations: [VMGuestAgentVersion: DisplayRepresentation] = [
        .upToDate: "Up to Date",
        .olderVersion: "Older Version",
        .neverConnected: "Never Connected",
    ]

    /// The bucket this case names.
    var bucket: VMGuestAgentBucket {
        switch self {
        case .upToDate: .upToDate
        case .olderVersion: .olderVersion
        case .neverConnected: .neverConnected
        }
    }

    /// The case naming `bucket`.
    init(_ bucket: VMGuestAgentBucket) {
        self =
            switch bucket {
            case .upToDate: .upToDate
            case .olderVersion: .olderVersion
            case .neverConnected: .neverConnected
            }
    }
}
