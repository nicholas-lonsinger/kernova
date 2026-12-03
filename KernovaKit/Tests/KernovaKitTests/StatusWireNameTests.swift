import Foundation
import KernovaCommandModel
import KernovaTestSupport
import Testing

/// The names a VM's state and a guest agent's status cross the wire by — what
/// `kernova list` and `kernova info --format json` print and AppleScript's
/// text properties read, which scripts compare against.
@Suite("Status wire names", .caseScoped)
struct StatusWireNameTests {
    @Test(
        "Every fact a VM's state or a guest agent reports crosses as the name scripts compare against, and reads back")
    func everyStatusCrossesAsItsName() {
        let statuses: [(VMStatus, String)] = [
            (.stopped, "stopped"), (.initialBoot, "initialBoot"), (.suspended, "suspended"),
            (.running, "running"), (.paused, "paused"), (.heldByAnotherCopy, "heldByAnotherCopy"),
            (.preparing, "preparing"),
        ]
        let operations: [(VMHoldingOperation, String)] = [
            (.starting, "starting"), (.restoringSavedState, "restoringSavedState"),
            (.installingMacOS, "installingMacOS"), (.downloadingInstallerImage, "downloadingInstallerImage"),
            (.revertingToSnapshot, "revertingToSnapshot"), (.revertingToBaseline, "revertingToBaseline"),
            (.pausing, "pausing"), (.resuming, "resuming"), (.suspending, "suspending"),
            (.takingSnapshot, "takingSnapshot"), (.deletingSnapshot, "deletingSnapshot"),
            (.attachingUSBAccessory, "attachingUSBAccessory"), (.detachingUSBAccessory, "detachingUSBAccessory"),
            (.updatingRemovableMedia, "updatingRemovableMedia"), (.forceStopping, "forceStopping"),
            (.discardingSavedState, "discardingSavedState"), (.deleting, "deleting"),
            (.creatingStorageDisk, "creatingStorageDisk"), (.removingStorageDisk, "removingStorageDisk"),
            (.creatingRemovableDisk, "creatingRemovableDisk"), (.cloning, "cloning"), (.creating, "creating"),
            (.creatingClone, "creatingClone"), (.importing, "importing"), (.cancelling, "cancelling"),
        ]
        let failures: [(VMFailureKind, String)] = [
            (.start, "start"), (.resume, "resume"), (.suspend, "suspend"), (.stoppedWithError, "stoppedWithError"),
        ]
        let owed: [(VMOwedWork, String)] = [
            (.start, "start"), (.resume, "resume"), (.restart, "restart"), (.takeSnapshot, "takeSnapshot"),
            (.clone, "clone"),
        ]
        let guests: [(VMGuestState, String)] = [
            (.executing, "executing"), (.paused, "paused"),
        ]
        let stops: [(VMPendingStop, String)] = [(.forceStop, "forceStop"), (.byOperation, "byOperation")]
        let attachments: [(VMNetworkAttachment, String)] = [
            (.attached, "attached"), (.bridgedFallback, "bridgedFallback"), (.detached, "detached"),
            (.detachedRetrying, "detachedRetrying"),
        ]
        let agents: [(VMAgentStatus, String)] = [
            (.waiting, "waiting"), (.agent(.current), "current"), (.agent(.connected), "connected"),
            (.agent(.outdated), "outdated"), (.agent(.reinstallNeeded), "reinstallNeeded"),
            (.agent(.updating), "updating"), (.agent(.disconnected), "disconnected"),
        ]

        #expect(statuses.count == VMStatus.allCases.count)
        #expect(failures.count == VMFailureKind.allCases.count)
        #expect(operations.count == VMHoldingOperation.allCases.count)
        #expect(owed.count == VMOwedWork.allCases.count)
        for (value, name) in statuses { expectCrossing(value, as: name) }
        for (value, name) in failures { expectCrossing(value, as: name) }
        for (value, name) in operations { expectCrossing(value, as: name) }
        for (value, name) in owed { expectCrossing(value, as: name) }
        for (value, name) in guests { expectCrossing(value, as: name) }
        for (value, name) in stops { expectCrossing(value, as: name) }
        for (value, name) in attachments { expectCrossing(value, as: name) }
        for (value, name) in agents { expectCrossing(value, as: name) }
    }

    /// Expects `value` to encode as the bare JSON string `name`, and that
    /// string to decode as `value`.
    private func expectCrossing<Value: Codable & Equatable>(_ value: Value, as name: String) {
        let json = "[\"\(name)\"]"
        let encoded = (try? JSONEncoder().encode([value])).map { String(decoding: $0, as: UTF8.self) }
        #expect(encoded == json)
        let decoded = try? JSONDecoder().decode([Value].self, from: Data(json.utf8))
        #expect(decoded == [value])
    }
}
