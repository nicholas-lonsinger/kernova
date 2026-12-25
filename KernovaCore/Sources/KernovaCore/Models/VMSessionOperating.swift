import Foundation
import KernovaAgentHost

// MARK: - Session Events

/// A lifecycle event a session delivered on its queue.
package enum VMSessionEvent: Sendable {
    case guestDidStop
    case didStopWithError(any Error)
    /// The session's own stop (``VMSessionOperating/stop()``) completed: the
    /// VM has stopped.
    case stopDidComplete
    /// The session's own stop failed with the error Virtualization reported.
    case stopDidFail(any Error)
    /// The network device's attachment is gone without Kernova detaching it:
    /// VZ's attachment-disconnect callback, or the session's own install
    /// finding nothing to build.
    case networkAttachmentDisconnected(any Error)
    /// A passthrough accessory's host device went away. VZ has already detached
    /// it, so the receiver only drops its own record of the attachment.
    case usbPassthroughDeviceDidDisconnect(UUID)
}

/// The sink a session delivers its events into.
///
/// Called on the session's queue with the session's `id`, so the receiver can
/// hop to the main actor and drop events from a session it no longer holds.
package struct VMSessionEvents: Sendable {
    package let handle: @Sendable (UUID, VMSessionEvent) -> Void
}

// MARK: - Session Errors

/// Failures a session's device operations report; the calling service maps
/// them onto its user-facing error type.
package enum VMSessionError: Error {
    case usbControllerUnavailable
    case usbDeviceNotFound
}

// MARK: - Session

/// One VM's live session, as the code that holds it drives it — every
/// operation whose arguments are Kernova values.
///
/// The engine makes each session and hands it to ``VMActivity`` to hold; an
/// operation whose arguments are Virtualization objects is the engine's own,
/// on the concrete session.
package protocol VMSessionOperating: AnyObject, VMSnapshotSessionOperating {
    /// Session identity, carried by every delivered event so the owner can
    /// drop events from a session it has already replaced.
    var id: UUID { get }

    // A configuration fact snapshotted at creation, so main-actor guards on
    // device presence stay synchronous.
    var hasUSBController: Bool { get }

    /// Boots the guest from its disks as `boot` asks, which `execution` admits
    /// only once its session is marked unsettled.
    func start(_ boot: VMGuestBoot, _ execution: borrowing VMGuestExecution) async throws

    /// Sends the VM a stop and returns at once, its completion arriving as
    /// ``VMSessionEvent/stopDidComplete`` or ``VMSessionEvent/stopDidFail(_:)``
    /// — so nothing waits on a completion that may never come.
    func stop()

    /// Requests a graceful ACPI shutdown.
    func requestStop() async throws

    /// Attaches the disk image at `url` as a USB mass storage device on the
    /// XHCI controller, under `uuid` when given, answering the attached
    /// device's UUID.
    ///
    /// Throws `VMSessionError.usbControllerUnavailable` when the VM has no
    /// controller, or the framework's error for an image it cannot open.
    func attachMassStorage(url: URL, readOnly: Bool, uuid: UUID?) async throws -> UUID

    /// The agent hub's transport on this session's socket device, `nil` when
    /// the VM has none.
    func makeAgentTransport() -> (any GuestStreamTransport)?

    /// Sets the share the VM's macOS automount device carries to `share`, then
    /// runs `installed` on the session's queue, once the device no longer
    /// carries what it did before.
    func applyDirectoryShare(_ share: MacOSDirectoryShare, installed: @escaping @Sendable () -> Void)
}
