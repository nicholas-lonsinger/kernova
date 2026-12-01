import Foundation
import KernovaCommandModel
import KernovaLogging

/// Turns a serialized ``VMCommandRequest`` into a ``VMCommandCore`` call and
/// the answer back into a ``VMCommandResponse``.
///
/// The whole wire boundary: it decodes, dispatches, and encodes, and decides
/// nothing else — the grant a sandboxed client's named path needs included,
/// which the verb that acts on the path obtains for itself.
@MainActor
package struct VMCommandEnvelopeRouter {
    nonisolated private static let logger = KernovaLogger(
        subsystem: "app.kernova", category: "VMCommandEnvelopeRouter")

    let commands: VMCommandCore

    package init(commands: VMCommandCore) {
        self.commands = commands
    }

    // MARK: - Bytes

    /// Reads one encoded request, or the refusal a transport delivers in its
    /// place.
    ///
    /// An envelope refusal is a frame, not a thrown error: the peer asked a
    /// question and is owed an answer, and only the transport can send one.
    nonisolated func decode(_ data: Data) -> Result<VMCommandRequest, VMCommandTransportRefusal> {
        let request: VMCommandRequest
        do {
            let version = try VMCommandVersionHeader.protocolVersion(of: data)
            guard version == VMCommandRequest.currentProtocolVersion else {
                return .failure(
                    .unsupportedProtocolVersion(peer: version, expected: VMCommandRequest.currentProtocolVersion))
            }
            request = try JSONDecoder().decode(VMCommandRequest.self, from: data)
        } catch {
            return .failure(.undecodableRequest(error.localizedDescription))
        }
        return .success(request)
    }

    /// Serializes one response for the wire.
    nonisolated func encode(_ response: VMCommandResponse) -> Data {
        do {
            return try JSONEncoder().encode(response)
        } catch {
            // Every payload is a `Codable` value this module owns, so nothing
            // here has an encodable shape that can fail at runtime.
            Self.logger.log(
                .fault,
                "A response could not be encoded: \(error.localizedDescription, privacy: .public)")
            assertionFailure("A response could not be encoded: \(error)")
            let fallback = VMCommandResponse(
                result: .failure(
                    .operationFailed(
                        verb: .list, title: nil,
                        message: "The answer could not be encoded.", recovery: nil)))
            return (try? JSONEncoder().encode(fallback)) ?? Data()
        }
    }

    // MARK: - Dispatch

    /// Runs one request against the core.
    ///
    /// A ``CommandError`` becomes a `.failure` result rather than a thrown
    /// error: a refusal is an answer, and every transport has to deliver it.
    /// A settings edit answers with the Ephemeral revert notices owed for the
    /// commits made in its task, and any child task it spawns, before this
    /// response is built (``VMConfigurationCommitRecord``) — a failure after
    /// one landed included.
    func respond(to request: VMCommandRequest) async -> VMCommandResponse {
        guard request.verb.editsSettings else {
            return VMCommandResponse(result: await result(of: request))
        }
        let record = VMConfigurationCommitRecord()
        let result = await VMConfigurationCommitRecord.$current.withValue(record) {
            await self.result(of: request)
        }
        return VMCommandResponse(result: result, notices: commands.ephemeralRevertNotices(record))
    }

    /// What `request`'s verb answers, its refusal included.
    ///
    /// A verb first waits on the bundle reads under way that can change its
    /// answer (``VMCommandCore/awaitReads(changing:)``), for as long as its
    /// caller stays connected.
    private func result(of request: VMCommandRequest) async -> VMCommandResponse.Result {
        do {
            if let subject = request.verb.subject { await commands.awaitReads(changing: subject) }
            try Task.checkCancellation()
            return try await dispatch(request.verb)
        } catch let error as CommandError {
            return .failure(error.dto)
        } catch is CancellationError where Task.isCancelled {
            // The transport cancels a verb whose caller hung up, so there is
            // nobody left to read this answer.
            Self.logger.log(
                .notice, "\(request.verb.verb.rawValue, privacy: .public) ended: its caller hung up")
            return .failure(
                .operationFailed(
                    verb: request.verb.verb, title: nil, message: "The request was cancelled.",
                    recovery: nil))
        } catch {
            Self.logger.log(
                .error,
                "\(String(describing: request.verb), privacy: .public) failed outside the command vocabulary: \(error.localizedDescription, privacy: .public)"
            )
            return .failure(
                .operationFailed(
                    verb: request.verb.verb, title: nil,
                    message: error.localizedDescription, recovery: nil))
        }
    }

    private func dispatch(_ verb: VMCommandRequest.Verb) async throws -> VMCommandResponse.Result {
        switch verb {
        case .list(let query):
            return .summaries(await commands.list(try commands.selection(for: query, verb: .list)))
        case .groups:
            return .groups(try await commands.groups())
        case .info(let selector):
            return .info(try await commands.info(selector))
        case .ipAddress(let selector):
            return .ipAddress(try commands.ipAddress(of: selector))
        case .snapshots(let selector):
            return .snapshots(try commands.snapshots(of: selector))
        case .snapshotSizes(let selector):
            return .snapshotSizes(try await commands.snapshotSizes(of: selector))
        case .sharedDirectories(let selector):
            return .sharedDirectories(try commands.sharedDirectories(of: selector))
        case .storageDisks(let selector):
            return .storageDisks(try await commands.storageDisks(of: selector))
        case .usbAccessories(let selector):
            return .usbAccessories(try commands.usbAccessories(of: selector))
        case .availableUSBAccessories:
            return .usbAccessories(try commands.availableUSBAccessories())
        case .usbPairings(let selector):
            return .usbPairings(try commands.usbPairings(of: selector))
        case .forgetUSBPairing(let selector, let key):
            try commands.forgetUSBPairing(selector, key: key)
            return .ok
        case .networks:
            return .networks(try commands.networks())
        case .createNetwork(let name, let kind):
            return .network(try commands.createNetwork(name: name, kind: kind))
        case .renameNetwork(let network, let newName):
            try commands.renameNetwork(network, to: newName)
            return .ok
        case .deleteNetwork(let network):
            try commands.deleteNetwork(network)
            return .ok
        case .wait(let selector, let condition, let timeout):
            return .info(try await commands.wait(selector, until: condition, timeout: timeout))

        case .start(let selector, let recovery, let consent):
            try await commands.start(selector, recovery: recovery, consent: consent)
            return .ok
        case .cancelGuestSetup(let selector, let consent):
            try commands.cancelGuestSetup(selector, consent: consent)
            return .ok
        case .stop(let selector, let disposition, let consent, let timeout):
            try await commands.stop(
                selector, disposition: disposition, consent: consent, timeout: timeout)
            return .ok
        case .pause(let selector):
            try await commands.pause(selector)
            return .ok
        case .resume(let selector, let consent):
            try await commands.resume(selector, consent: consent)
            return .ok
        case .suspend(let selector):
            try await commands.suspend(selector)
            return .ok
        case .restart(let selector, let disposition, let timeout, let consent):
            try await commands.restart(
                selector, disposition: disposition, timeout: timeout, consent: consent)
            return .ok
        case .groupAction(let action, let group):
            return .groupAction(try await commands.groupAction(action, on: group))
        case .open(let selector):
            try commands.open(selector)
            return .ok
        case .reveal(let selector):
            try commands.reveal(selector)
            return .ok
        case .showInFinder(let selector):
            try commands.showInFinder(selector)
            return .ok

        case .takeSnapshot(let selector, let name, let notes):
            return .snapshot(
                try await commands.takeSnapshot(
                    selector, name: name, notes: notes, asEphemeralBaseline: false))
        case .revertToSnapshot(let selector, let snapshot, let consent):
            try await commands.revertToSnapshot(selector, snapshot: snapshot, consent: consent)
            return .ok
        case .deleteSnapshot(let selector, let snapshot, let consent):
            try await commands.deleteSnapshot(selector, snapshot: snapshot, consent: consent)
            return .ok
        case .renameSnapshot(let selector, let snapshot, let newName):
            try commands.renameSnapshot(selector, snapshot: snapshot, to: newName)
            return .ok
        case .setSnapshotNotes(let selector, let snapshot, let notes):
            try commands.setSnapshotNotes(selector, snapshot: snapshot, notes: notes)
            return .ok

        case .clone(let selector, let outcome, let waitForOutcome):
            return .summary(
                try await commands.clone(
                    selector, outcome: outcome, waitForOutcome: waitForOutcome))
        case .rename(let selector, let newName):
            try commands.rename(selector, to: newName)
            return .ok
        case .delete(let selector, let permanently, let alsoRemoving, let consent):
            try await commands.delete(
                selector, permanently: permanently, alsoRemoving: Set(alsoRemoving),
                consent: consent)
            return .ok
        case .importVM(let path, let waitForOutcome):
            return .summary(try await commands.importVM(atPath: path, waitForOutcome: waitForOutcome))
        case .cancelPreparing(let selector, let consent):
            try commands.cancelPreparing(selector, consent: consent)
            return .ok

        case .editStorageDisk(let selector, let edit):
            try await apply(edit, to: selector)
            return .ok
        case .editRemovableMedia(let selector, let edit):
            try await apply(edit, to: selector)
            return .ok
        case .editSharedDirectory(let selector, let edit):
            try await apply(edit, to: selector)
            return .ok
        case .editUSBAccessory(let selector, let edit):
            try await apply(edit, to: selector)
            return .ok

        case .guestAgentDisk(let selector, let edit):
            switch edit {
            case .mount(let awaiting): _ = try await commands.mountGuestAgentDisk(selector, awaiting: awaiting)
            case .unmount: try commands.unmountGuestAgentDisk(selector)
            }
            return .ok

        case .configurationKeys:
            return .configurationKeys(commands.configurationKeys())
        case .configuration(let selector, let keys):
            return .configuration(try await commands.configuration(selector, keys: keys))
        case .setConfiguration(let selector, let assignments, let consent):
            return .configuration(
                try commands.setConfiguration(
                    selector, assignments: assignments, consent: consent))

        case .quit:
            commands.quit()
            return .ok
        }
    }

    /// One storage-disk edit, dispatched on the payload the verb carries.
    private func apply(_ edit: StorageDiskEdit, to selector: VMSelector) async throws {
        switch edit {
        case .create(let sizeInGB):
            try await commands.createStorageDisk(selector, sizeInGB: sizeInGB)
        case .remove(let disk, let trashFile, let consent):
            try await commands.removeStorageDisk(
                selector, disk: disk, trashFile: trashFile, consent: consent)
        case .rename(let disk, let newLabel):
            try commands.renameStorageDisk(selector, disk: disk, to: newLabel)
        case .setNotes(let disk, let notes):
            try commands.setStorageDiskNotes(selector, disk: disk, notes: notes)
        case .setReadOnly(let disk, let readOnly):
            try commands.setStorageDiskReadOnly(selector, disk: disk, readOnly: readOnly)
        case .reorder(let order):
            try commands.reorderStorageDisks(selector, order: order)
        }
    }

    /// One USB accessory edit, dispatched on the payload the verb carries.
    private func apply(_ edit: USBAccessoryEdit, to selector: VMSelector) async throws {
        switch edit {
        case .attach(let accessory):
            try await commands.attachUSBAccessory(selector, accessory: accessory)
        case .detach(let device):
            try await commands.detachUSBAccessory(selector, device: device)
        }
    }

    /// One removable-media edit, dispatched on the payload the verb carries.
    private func apply(_ edit: RemovableMediaEdit, to selector: VMSelector) async throws {
        switch edit {
        case .remove(let item, let trashFile, let consent):
            try await commands.removeRemovableMedia(
                selector, item: item, trashFile: trashFile, consent: consent)
        case .eject(let item):
            try commands.ejectRemovableMedia(selector, item: item)
        case .rename(let item, let newLabel):
            try commands.renameRemovableMedia(selector, item: item, to: newLabel)
        case .setNotes(let item, let notes):
            try commands.setRemovableMediaNotes(selector, item: item, notes: notes)
        case .setReadOnly(let item, let readOnly):
            try commands.setRemovableMediaReadOnly(selector, item: item, readOnly: readOnly)
        }
    }

    /// One shared-directory edit, dispatched on the payload the verb carries.
    private func apply(_ edit: SharedDirectoryEdit, to selector: VMSelector) async throws {
        switch edit {
        case .add(let path, let readOnly):
            try await commands.addSharedDirectory(selector, path: path, readOnly: readOnly)
        case .removePath(let path):
            try commands.removeSharedDirectory(selector, path: path)
        case .remove(let directory):
            try commands.removeSharedDirectory(selector, directory: directory)
        case .setReadOnly(let directory, let readOnly):
            try commands.setSharedDirectoryReadOnly(
                selector, directory: directory, readOnly: readOnly)
        }
    }
}

extension VMCommandRequest.Verb {
    /// What the verb asks about, for the reads it waits on
    /// (``VMCommandCore/readsCanChange(_:)``): `nil` for one whose answer no
    /// bundle read can change, and for `list`, `groups` and a group action,
    /// whose core verbs wait themselves.
    ///
    /// A network's delete is refused while any VM is set to join it, so it is
    /// about every VM, as the listing of networks with their members is.
    fileprivate var subject: VMRequestSubject? {
        switch self {
        case .info(let selector), .ipAddress(let selector), .snapshots(let selector),
            .snapshotSizes(let selector), .sharedDirectories(let selector), .storageDisks(let selector),
            .usbAccessories(let selector), .forgetUSBPairing(let selector, _),
            .wait(let selector, _, _), .start(let selector, _, _), .cancelGuestSetup(let selector, _),
            .stop(let selector, _, _, _), .pause(let selector), .resume(let selector, _),
            .suspend(let selector), .restart(let selector, _, _, _), .open(let selector),
            .reveal(let selector), .showInFinder(let selector), .takeSnapshot(let selector, _, _),
            .revertToSnapshot(let selector, _, _), .deleteSnapshot(let selector, _, _),
            .renameSnapshot(let selector, _, _), .setSnapshotNotes(let selector, _, _),
            .clone(let selector, _, _), .rename(let selector, _), .delete(let selector, _, _, _),
            .cancelPreparing(let selector, _), .editStorageDisk(let selector, _),
            .editRemovableMedia(let selector, _), .editSharedDirectory(let selector, _),
            .editUSBAccessory(let selector, _), .guestAgentDisk(let selector, _),
            .configuration(let selector, _), .setConfiguration(let selector, _, _):
            .vm(selector)
        case .usbPairings(let selector):
            selector.map(VMRequestSubject.vm)
        case .networks, .deleteNetwork:
            .everyVM
        case .list, .groups, .groupAction, .availableUSBAccessories, .createNetwork, .renameNetwork,
            .importVM, .configurationKeys, .quit:
            nil
        }
    }

    /// Whether this verb is an edit of settings — the verbs whose answer
    /// carries an Ephemeral revert notice. Running, snapshotting and copying a
    /// VM are not, nor is mounting the agent installer, an item that ejects
    /// itself: what they write to its configuration is no setting the user
    /// changed.
    fileprivate var editsSettings: Bool {
        switch self {
        case .setConfiguration, .editStorageDisk, .editRemovableMedia, .editSharedDirectory,
            .editUSBAccessory, .forgetUSBPairing, .rename,
            .createNetwork, .renameNetwork, .deleteNetwork:
            true
        case .list, .groups, .info, .ipAddress, .snapshots, .snapshotSizes, .sharedDirectories,
            .storageDisks, .usbAccessories, .availableUSBAccessories, .usbPairings, .networks,
            .wait, .configurationKeys, .configuration,
            .start, .cancelGuestSetup, .stop, .pause, .resume, .suspend, .restart, .groupAction,
            .guestAgentDisk, .open, .reveal, .showInFinder,
            .takeSnapshot, .revertToSnapshot, .deleteSnapshot, .renameSnapshot, .setSnapshotNotes,
            .clone, .delete, .importVM, .cancelPreparing, .quit:
            false
        }
    }
}
