import Foundation
import KernovaLogging

/// How a live guest's state is written beside the bundle's files, over the
/// session's own operations — the same steps for the engine's session and a
/// test's scripted one.
@MainActor
package enum VMLiveStateCapture {
    // The engine's category: each record is part of a VirtualizationService
    // operation.
    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "VirtualizationService")

    /// The one body every capture that keeps the guest runs: `prepare` lays
    /// down the destination before the guest is touched, then inside one pause
    /// the guest's memory is written where `savingStateTo` says and `copy`
    /// copies the disks beside it.
    ///
    /// Answers the guest handed back live as it was found — on a failure too
    /// (``handingBackOnFailure(_:session:_:)``), which leaves whatever
    /// `prepare` laid down for the caller to discard.
    package static func captureWarm<Prepared: Sendable>(
        _ capture: borrowing VMCaptureContext, session: any VMSnapshotSessionOperating,
        prepare: () async throws -> Prepared,
        savingStateTo saveFileURL: (Prepared) -> URL,
        copy: (Prepared) async throws -> Void
    ) async -> VMOperationEnding<Void> {
        await handingBackOnFailure(capture.operation, session: session) { wasRunning in
            let prepared = try await prepare()
            try await writeState(capture.operation, session: session, to: saveFileURL(prepared))
            try await copy(prepared)
            // Conditional because `resumeIfPaused` reads VZ's `state`, which
            // does not say who paused the guest: one the user paused stays
            // paused. A session that ended while the disks copied left a
            // complete capture, and nothing to resume.
            if wasRunning, capture.operation.sessionID != nil {
                try await capture.operation.resumeGuestIfPaused(session)
            }
            return .rest(.live, ())
        }
    }

    /// A suspend's whole body over `session`: the guest's state written into
    /// the bundle's suspend slot, and the session ended, parked on that slot.
    ///
    /// A write that returned is a complete slot, kept and parked on even when
    /// Virtualization has ended the session since. A write that threw leaves
    /// the slot however far it got — which a relaunch would offer as a
    /// resumable session that cannot restore — so the slot is dropped before
    /// the guest is handed back (``handingBackOnFailure(_:session:_:)``).
    package static func suspend(
        _ context: borrowing VMOperationContext, session: any VMSnapshotSessionOperating
    ) async throws -> VMOperationEnding<Void> {
        guard context.sessionID != nil else { throw VirtualizationError.noVirtualMachine }
        return await handingBackOnFailure(context, session: session) { _ in
            do {
                try await writeState(context, session: session, to: context.bundle.saveFileURL)
            } catch {
                logger.log(
                    .error,
                    "Failed to save VM '\(context.instance.name, privacy: .public)': \(error.localizedDescription, privacy: .public)"
                )
                context.bundle.removeSaveFile()
                throw error
            }
            // No sidecar metadata is needed beside the save file: removable media
            // carry stable UUIDs and storage disks stable virtio block identifiers
            // in `config`, and VZ matches both on restore.
            context.parkedSession()
            context.endSession()
            logger.log(.notice, "Saved state for VM '\(context.instance.name, privacy: .public)'")
            return .rest(.atRest(.stopped), ())
        }
    }

    // MARK: Writing a live guest's state

    /// The authority of a write of a live guest's state, which only this file
    /// can make: what `saveMachineState` takes, and what owes back an accessory
    /// taken off for the write (``VMOperationContext/takeAccessoryOff(_:_:_:)``).
    package struct SaveGrant: Sendable {
        fileprivate init() {}
    }

    /// Runs `write`, which writes the guest's state, handing it whether the
    /// guest was found executing — and, when it throws, hands the guest back as
    /// it was found, on the session it still has.
    ///
    /// Virtualization leaves the virtual machine's state unchanged by a save
    /// that fails (`VZVirtualMachine.saveMachineStateTo(url:completionHandler:)`),
    /// so the guest is intact wherever `write` stopped, paused at worst: one
    /// found executing is resumed, and one that cannot be is left paused, which
    /// Resume retries.
    private static func handingBackOnFailure(
        _ context: borrowing VMOperationContext, session: any VMSnapshotSessionOperating,
        _ write: (_ wasRunning: Bool) async throws -> VMOperationEnding<Void>
    ) async -> VMOperationEnding<Void> {
        let wasRunning = context.instance.lifecycle.guestIsExecuting
        do { return try await write(wasRunning) } catch {
            if wasRunning, context.sessionID != nil {
                do { try await context.resumeGuestIfPaused(session) } catch {
                    logger.log(
                        .warning,
                        "Could not resume '\(context.instance.name, privacy: .public)' after writing its state failed: \(error.localizedDescription, privacy: .public)"
                    )
                }
            }
            return .failed(.live, error)
        }
    }

    /// Takes every passthrough USB accessory off the guest, pauses it and
    /// writes its state into `url` — the one call to `saveMachineState` — then
    /// records this build as its writer (``SavedStateVersion``), so only a
    /// completed write carries one.
    ///
    /// No saved state holds host hardware. A passthrough device restores two
    /// ways (docs/research/2026-10-02-vz-restore-matches-usb-passthrough-devices.md):
    /// naming it under the `uuid` it was saved with is the one
    /// `VZUSBDeviceConfiguration.uuid` documents, but VZ checks nothing about
    /// the hardware behind that `uuid`, and the resumed guest would trust its
    /// cached view of a drive the Mac or another VM may have written since;
    /// leaving it out restored on the one host build measured, and no vendor
    /// documents it. Taking it off before the write keeps a restore resting on
    /// neither. An installer disk stays attached: what the guest holds is the
    /// VM's own copy, whose bytes nothing changes (``GuestAgentDiskCopies``).
    ///
    /// A record that can't be written leaves the state without one rather than
    /// failing the save: the version only describes the state.
    private static func writeState(
        _ context: borrowing VMOperationContext, session: any VMSnapshotSessionOperating, to url: URL
    ) async throws {
        try await detachUSBAccessories(context, session: session)
        try await context.pauseGuestIfRunning(session)
        try await session.saveMachineState(to: url, SaveGrant())
        let instance = context.instance
        do {
            try SavedStateVersion.record(instance.bundleProducts.versionLabel, at: url)
        } catch {
            logger.log(
                .error,
                "Could not record which Kernova saved '\(instance.name, privacy: .public)': \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// Takes every passthrough USB accessory off the VM `context` holds before
    /// its state is written, for the reason ``writeState(_:session:to:)`` gives.
    ///
    /// A device the controller no longer holds is a success — an unplug got
    /// there first, and the post-condition already holds. Anything else throws:
    /// a state still carrying a passthrough device restores only by one of the
    /// two ways, so the save fails where the user can see it rather than
    /// write one.
    private static func detachUSBAccessories(
        _ context: borrowing VMOperationContext, session: any VMSnapshotSessionOperating
    ) async throws {
        for item in context.instance.liveUSBAccessories {
            if item.accessory.identity == nil {
                logger.log(
                    .warning,
                    "Nothing durable identifies USB accessory \(item.accessory.displayName, privacy: .public): it will not go back on '\(context.instance.name, privacy: .public)' by itself"
                )
            }
            try await context.takeAccessoryOff(item, SaveGrant()) {
                do {
                    try await session.detachUSBDevice(uuid: item.deviceID)
                    // A .notice because it is an irreversible action on the user's
                    // own hardware: the device resets and the host takes it back,
                    // and nothing else in the log says a save did that.
                    logger.log(
                        .notice,
                        "Took USB accessory \(item.accessory.displayName, privacy: .public) off '\(context.instance.name, privacy: .public)' before writing its state"
                    )
                } catch VMSessionError.usbDeviceNotFound {
                    logger.log(
                        .notice,
                        "USB accessory \(item.accessory.displayName, privacy: .public) was already off '\(context.instance.name, privacy: .public)' before the save"
                    )
                }
            }
        }
    }
}
