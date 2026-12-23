import Foundation
import KernovaCommandModel

extension VMVerbVocabulary {
    /// How a script names a verb: the term `Kernova.sdef` gives the command
    /// that runs it, or the standard-suite phrase that reaches it.
    ///
    /// A verb no script reaches has none — the `IP address` property included,
    /// which answers from the `virtual machine` read.
    package static let appleScript = VMVerbVocabulary { verb in
        switch verb {
        case .start: "start"
        case .stop: "stop"
        case .restart: "restart"
        case .cancelRestart: "cancel restart"
        case .pause: "pause"
        case .resume: "resume"
        case .suspend: "suspend"
        case .reconnectNetwork: "reconnect network"
        case .reveal: "reveal"
        case .list: "get virtual machines"
        case .info: "get virtual machine"
        case .storageDisks: "get storage disks"
        case .configuration: "get settings"
        case .configurationKeys: "get summary of setting"
        case .setConfiguration: "change"
        case .networks: "get networks"
        case .createNetwork: "make new network"
        case .renameNetwork: "set name of network"
        case .deleteNetwork: "delete network"
        case .snapshots: "get snapshots"
        case .snapshotSizes: "get size of snapshot"
        case .takeSnapshot: "make new snapshot"
        case .revertToSnapshot: "revert to"
        case .deleteSnapshot: "delete snapshot"
        case .renameSnapshot: "set name of snapshot"
        case .setSnapshotNotes: "set notes of snapshot"
        case .clone: "duplicate"
        case .rename: "set name"
        case .delete: "delete"
        case .importVM: "import"
        case .cancelPreparing: "cancel copy"
        case .cancelGuestSetup: "cancel guest setup"
        case .groups: "get smart groups, get folders"
        case .sharedDirectories: "get shared directories"
        case .editSharedDirectory: "make new shared directory, delete shared directory"
        case .usbAccessories: "get USB accessories of virtual machine"
        case .availableUSBAccessories: "get USB accessories"
        case .editUSBAccessory: "attach, detach"
        case .usbPairings: "get remembered USB accessories"
        case .forgetUSBPairing: "delete remembered USB accessory"
        // The standard suite's `quit` is a quit Apple event, which the app
        // classifies by its sender rather than running this verb.
        case .quit, .ipAddress, .wait, .open, .showInFinder, .create, .editStorageDisk, .editRemovableMedia,
            .guestAgentDisk:
            nil
        }
    }
}
