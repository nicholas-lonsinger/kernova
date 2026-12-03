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

    /// The one body every capture from a live VM runs: `prepare` lays down
    /// the destination before the guest is touched, then inside one pause the
    /// guest's memory is written where `savingStateTo` says — through
    /// ``captureLiveState(_:session:wasRunning:saveFileURL:captureDisks:)`` —
    /// and `copy` copies the disks beside it.
    ///
    /// Answers the guest handed back live — put back the way it was found,
    /// or, on a failure, which leaves whatever `prepare` laid down for the
    /// caller to discard, where
    /// ``guestAfterFailedWarmCapture(_:_:session:wasRunning:)`` left it.
    package static func captureWarm<Prepared: Sendable>(
        _ instance: VMInstance, _ capture: borrowing VMCaptureContext,
        session: any VMSnapshotSessionOperating,
        prepare: () async throws -> Prepared,
        savingStateTo saveFileURL: (Prepared) -> URL,
        copy: (Prepared) async throws -> Void
    ) async -> VMOperationEnding<Void> {
        let wasRunning = instance.lifecycle.guestIsExecuting
        do {
            let prepared = try await prepare()
            try await captureLiveState(
                capture, session: session, wasRunning: wasRunning, saveFileURL: saveFileURL(prepared)
            ) {
                try await copy(prepared)
            }
        } catch {
            await guestAfterFailedWarmCapture(
                instance, capture.operation, session: session, wasRunning: wasRunning)
            return .failed(.live, error)
        }
        return .rest(.live, ())
    }

    // MARK: Suspending

    /// A suspend's whole body over `session`: the guest's state written into
    /// the bundle's suspend slot (``suspendState(_:session:to:)``), and the
    /// session ended, parked on that slot.
    ///
    /// The slot is kept only when the write returned with the session still
    /// live. A write that threw, or one whose session ended before it
    /// returned, leaves the slot however far the write got — which a relaunch
    /// would offer as a resumable session that cannot restore — so the slot
    /// is dropped and the suspend fails: nothing was saved. A session that
    /// ended rests the VM where its end says, since a failure written over
    /// that end would report a state the save did not produce.
    package static func suspend(
        _ instance: VMInstance, _ context: borrowing VMOperationContext,
        session: any VMSnapshotSessionOperating
    ) async throws -> VMOperationEnding<Void> {
        guard context.sessionID != nil else { throw VirtualizationError.noVirtualMachine }
        do {
            try await suspendState(context, session: session, to: context.bundle.saveFileURL)
        } catch {
            logger.log(
                .error,
                "Failed to save VM '\(instance.name, privacy: .public)': \(error.localizedDescription, privacy: .public)"
            )
            context.bundle.removeSaveFile()
            let rest: VMOperationRest =
                context.sessionEnd == nil
                ? .atRest(.failed(message: error.localizedDescription)) : .afterSessionEnd
            return .failed(rest, error)
        }
        guard context.sessionEnd == nil else {
            context.bundle.removeSaveFile()
            logger.log(
                .notice,
                "VM '\(instance.name, privacy: .public)' lost its session mid-suspend — its partial saved state was dropped"
            )
            return .failed(.afterSessionEnd, VirtualizationError.sessionEndedBeforeSave)
        }
        // No sidecar metadata is needed beside the save file: removable media
        // carry stable UUIDs and storage disks stable virtio block identifiers
        // in `config`, and VZ matches both on restore.
        context.parkedSession()
        context.endSession()
        logger.log(.notice, "Saved state for VM '\(instance.name, privacy: .public)'")
        return .rest(.atRest(.stopped), ())
    }

    // MARK: Writing a live guest's state

    /// What `saveMachineState` takes, which only this file can make: the two
    /// entry points below are then the only way to write a live guest's state.
    package struct SaveGrant: Sendable {
        fileprivate init() {}
    }

    /// Writes the guest's state, as a suspend does, into `url`: every
    /// passthrough USB accessory taken off first, then the guest paused.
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
    package static func suspendState(
        _ context: borrowing VMOperationContext, session: any VMSnapshotSessionOperating, to url: URL
    ) async throws {
        try await detachUSBAccessories(context, session: session)
        try await writeState(context, session: session, to: url)
    }

    /// Writes the guest's live state into `saveFileURL` as a warm capture
    /// does, copies the disks beside it, and leaves the guest executing only
    /// if it was found executing. Each passthrough accessory taken off is owed
    /// back to the guest, which keeps running.
    ///
    /// The resume is conditional because `resumeIfPaused` reads VZ's `state`,
    /// which does not say who paused the guest: an unconditional call restarts
    /// a guest the user paused before asking for the snapshot.
    package static func captureLiveState(
        _ capture: borrowing VMCaptureContext,
        session: any VMSnapshotSessionOperating,
        wasRunning: Bool,
        saveFileURL: URL,
        captureDisks: () async throws -> Void
    ) async throws {
        try await detachUSBAccessories(owingReturns: capture, session: session)
        try await writeState(capture.operation, session: session, to: saveFileURL)
        try await captureDisks()
        // A session that ended while the disks copied left a complete
        // capture, and nothing to resume.
        if wasRunning, capture.operation.sessionID != nil {
            try await capture.operation.resumeGuestIfPaused(session)
        }
    }

    /// Pauses the guest and writes its state into `url` — the one call to
    /// `saveMachineState` — then records this build as its writer
    /// (``SavedStateVersion``), so only a completed write carries one.
    ///
    /// A record that can't be written leaves the state without one rather than
    /// failing the save: the version only describes the state.
    private static func writeState(
        _ context: borrowing VMOperationContext, session: any VMSnapshotSessionOperating, to url: URL
    ) async throws {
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
    /// its state is written, for the reason
    /// ``suspendState(_:session:to:)`` gives.
    ///
    /// A device the controller no longer holds is a success — an unplug got
    /// there first, and the post-condition already holds. Anything else throws:
    /// a state still carrying a passthrough device restores only by one of the
    /// two ways, so the save fails where the user can see it rather than
    /// write one.
    ///
    /// Each accessory is released as its device leaves, and the one that threw
    /// is kept, so what the guest still holds afterwards is exactly what this
    /// never reached.
    private static func detachUSBAccessories(
        _ context: borrowing VMOperationContext, session: any VMSnapshotSessionOperating
    ) async throws {
        for item in context.instance.liveUSBAccessories {
            try await detachUSBAccessory(item, context, session: session)
        }
    }

    /// ``detachUSBAccessories(_:session:)`` for a warm capture, whose guest
    /// is still running afterwards: each accessory is owed back to it
    /// (``VMCaptureContext/oweReturn(of:)``) just before its own detach —
    /// macOS can assign it back before the detach returns — and forgiven if
    /// that detach throws, so what is owed is exactly what the sweep took off.
    private static func detachUSBAccessories(
        owingReturns capture: borrowing VMCaptureContext, session: any VMSnapshotSessionOperating
    ) async throws {
        let instance = capture.operation.instance
        for item in instance.liveUSBAccessories {
            if item.accessory.identity == nil {
                logger.log(
                    .warning,
                    "USB accessory \(item.accessory.displayName, privacy: .public) will not go back on '\(instance.name, privacy: .public)' after the capture: nothing durable identifies it"
                )
            }
            capture.oweReturn(of: item)
            do {
                try await detachUSBAccessory(item, capture.operation, session: session)
            } catch {
                capture.forgiveReturn(of: item)
                throw error
            }
        }
    }

    /// Takes `item` off the VM `context` holds and releases it.
    private static func detachUSBAccessory(
        _ item: AttachedUSBAccessory, _ context: borrowing VMOperationContext,
        session: any VMSnapshotSessionOperating
    ) async throws {
        let instance = context.instance
        do {
            try await session.detachUSBDevice(uuid: item.deviceID)
            // A .notice because it is an irreversible action on the user's
            // own hardware: the device resets and the host takes it back,
            // and nothing else in the log says a save did that.
            logger.log(
                .notice,
                "Took USB accessory \(item.accessory.displayName, privacy: .public) off '\(instance.name, privacy: .public)' before writing its state"
            )
        } catch VMSessionError.usbDeviceNotFound {
            logger.log(
                .notice,
                "USB accessory \(item.accessory.displayName, privacy: .public) was already off '\(instance.name, privacy: .public)' before the save"
            )
        }
        context.releaseAccessory(deviceID: item.deviceID)
    }

    /// Puts a live guest back after a warm capture failed.
    ///
    /// The guest may be paused anywhere between the pause and the resume, so
    /// the recovery is to resume one found executing — and a guest that
    /// cannot be resumed is left paused, which Resume retries.
    package static func guestAfterFailedWarmCapture(
        _ instance: VMInstance, _ context: borrowing VMOperationContext,
        session: any VMSnapshotSessionOperating, wasRunning: Bool
    ) async {
        guard wasRunning, context.sessionID != nil else { return }
        do {
            try await context.resumeGuestIfPaused(session)
        } catch {
            logger.log(
                .warning,
                "Could not resume '\(instance.name, privacy: .public)' after a failed capture: \(error.localizedDescription, privacy: .public)"
            )
        }
    }
}
