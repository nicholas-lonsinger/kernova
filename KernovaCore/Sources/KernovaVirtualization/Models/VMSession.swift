import Foundation
import KernovaAgentHost
import KernovaCore
import KernovaLogging
import Virtualization

// MARK: - Queue Isolation

/// Isolation to one VM's queue before its session exists.
///
/// `VMSession` cannot create its own VM: an actor's initializer is isolated
/// only once every stored property is set, and the VM is what sets them.
private actor VMQueueIsolation {
    nonisolated let queue: DispatchSerialQueue

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    init(queue: DispatchSerialQueue) {
        self.queue = queue
    }

    func makeSession(
        id: UUID, configuration: sending VZVirtualMachineConfiguration, events: VMSessionEvents
    ) -> VMSession {
        let vm = VZVirtualMachine(configuration: configuration, queue: queue)
        // Read outside `assert`: its autoclosure would capture `vm`.
        let vmQueue = vm.queue
        assert(vmQueue === queue)
        let adapter = VMDelegateAdapter(sessionID: id, events: events)
        vm.delegate = adapter
        // A controller's delegate must be set on the VM's queue, which is this
        // one, and its callback arrives here too.
        var usbAdapter: AnyObject?
        if #available(macOS 27.0, *) {
            let usb = VMUSBControllerDelegateAdapter(sessionID: id, events: events)
            for controller in vm.usbControllers {
                controller.delegate = usb
            }
            usbAdapter = usb
        }
        return VMSession(
            id: id, queue: queue, vm: vm, events: events, delegateAdapter: adapter,
            usbDelegateAdapter: usbAdapter)
    }
}

// MARK: - Display Handle

/// Carries a `VZVirtualMachine` from its session to the one main-actor site
/// allowed to touch it: `VZVirtualMachineView.virtualMachine`.
///
/// `VZVirtualMachineView.h` (macOS 27.0) provides `VZVirtualMachineViewAdaptor`
/// for exactly this hand-off: "In Swift 6, assigning a non-Sendable
/// `VZVirtualMachine` to this view's virtualMachine property across isolation
/// boundaries is a compiler error. Use `VZVirtualMachineViewAdaptor` as a
/// Sendable alternative". Below a 27.0 deployment target the same crossing is
/// spelled `@unchecked Sendable`. This type is that one greppable
/// crossing — a one-line swap once the deployment target reaches 27.0.
package struct VMDisplayHandle: @unchecked Sendable {
    private let vm: VZVirtualMachine

    init(vm: VZVirtualMachine) {
        self.vm = vm
    }

    /// Shows the session's VM in `view`, assigning only when it isn't already.
    @MainActor
    package func attach(to view: VZVirtualMachineView) {
        if view.virtualMachine !== vm {
            view.virtualMachine = vm
        }
    }

    /// Clears whatever VM `view` is showing.
    @MainActor
    package static func detach(_ view: VZVirtualMachineView) {
        view.virtualMachine = nil
    }
}

// MARK: - VMSession

/// One VM's isolation domain: the only type that calls into a
/// `VZVirtualMachine` or any of its device objects, executing on the serial
/// queue the VM was created with.
///
/// `VZVirtualMachine.queue`'s documentation states the rule this actor
/// enforces: "Other properties or function calls on the VZVirtualMachine must
/// happen on this queue. The completion handlers from the asynchronous
/// functions are also invoked on this queue."
package actor VMSession: VMSessionOperating {
    /// The queue this VM was created with, and this actor's executor.
    nonisolated let queue: DispatchSerialQueue

    package nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    /// Session identity, carried by every delivered event so the owner can
    /// drop events from a session it has already replaced.
    package nonisolated let id: UUID

    package nonisolated let displayHandle: VMDisplayHandle

    // Configuration facts snapshotted at creation, so main-actor guards on
    // device presence stay synchronous.
    package nonisolated let hasVirtioSocketDevice: Bool
    package nonisolated let hasNetworkDevice: Bool
    package nonisolated let hasUSBController: Bool

    private let vm: VZVirtualMachine

    /// Where the session delivers its events — the delegate's, and its own
    /// stop's completion.
    private let events: VMSessionEvents

    /// VZ holds its delegate weakly; the session retains it.
    private let delegateAdapter: VMDelegateAdapter

    /// VZ holds a USB controller's delegate weakly too, so the session retains
    /// this one as well. Typed `AnyObject` because `VZUSBControllerDelegate` is
    /// macOS 27.0 and this type is not; nothing ever reads it back.
    private let usbDelegateAdapter: AnyObject?

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "VMSession")

    fileprivate init(
        id: UUID, queue: DispatchSerialQueue, vm: VZVirtualMachine, events: VMSessionEvents,
        delegateAdapter: VMDelegateAdapter, usbDelegateAdapter: AnyObject?
    ) {
        self.id = id
        self.queue = queue
        self.vm = vm
        self.events = events
        self.delegateAdapter = delegateAdapter
        self.usbDelegateAdapter = usbDelegateAdapter
        self.displayHandle = VMDisplayHandle(vm: vm)
        self.hasVirtioSocketDevice = vm.socketDevices.contains { $0 is VZVirtioSocketDevice }
        self.hasNetworkDevice = !vm.networkDevices.isEmpty
        self.hasUSBController = !vm.usbControllers.isEmpty
    }

    /// Creates the `VZVirtualMachine` on its own serial queue and wraps it in
    /// a session delivering into `events`.
    static func make(configuration: sending VZVirtualMachineConfiguration, events: VMSessionEvents) async -> VMSession {
        let id = UUID()
        let queue = DispatchSerialQueue(label: "app.kernova.vm.\(id.uuidString)", qos: .userInteractive)
        return await VMQueueIsolation(queue: queue)
            .makeSession(id: id, configuration: configuration, events: events)
    }

    // MARK: - Lifecycle

    // periphery:ignore:parameters execution - a capability: its type admits the caller
    /// Starts the guest, which `execution` admits only once its session is
    /// marked unsettled.
    func start(
        options: sending VZVirtualMachineStartOptions?, execution: borrowing VMGuestExecution
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            if let options {
                vm.start(options: options) { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            } else {
                vm.start { result in
                    continuation.resume(with: result)
                }
            }
        }
    }

    /// Sends the VM a stop, enqueued on the VM's queue in program order, and
    /// returns at once: the completion arrives as
    /// ``VMSessionEvent/stopDidComplete`` or ``VMSessionEvent/stopDidFail(_:)``.
    ///
    /// Nothing suspends on the completion handler: on macOS 27.2.1, with the
    /// VM process not answering, Virtualization never called it — not even
    /// after the process was killed, when `didStopWithError` did arrive
    /// (FB25600804).
    package nonisolated func stop() {
        queue.async {
            self.assumeIsolated { session in
                let (events, id) = (session.events, session.id)
                session.vm.stop { error in
                    // Called on the VM's queue, where its state is read.
                    let state = self.assumeIsolated { $0.vm.state }
                    events.handle(id, Self.stopCompletionEvent(error, state: state))
                }
            }
        }
    }

    /// What a stop's completion reports: the session ended — the stop
    /// succeeded, or failed on a VM no longer live — or the stop failed with
    /// the VM still live.
    ///
    /// `VZVirtualMachine.h` documents that a stop of a VM terminated by an
    /// internal error fails with that error and leaves the VM in the error
    /// state — which a VM whose process is ended from outside during the stop
    /// is, reporting `VZErrorDomain` code 1
    /// (docs/research/2026-11-17-sandboxed-app-cannot-end-vm-process.md). That
    /// stop got the end it asked for.
    static func stopCompletionEvent(_ error: (any Error)?, state: VZVirtualMachine.State) -> VMSessionEvent {
        guard let error, state.isLive else { return .stopDidComplete }
        return .stopDidFail(error)
    }

    /// Whether VZ reports the VM in a state it can be stopped from.
    var canStop: Bool { vm.canStop }

    /// Requests a graceful ACPI shutdown.
    package func requestStop() throws {
        try vm.requestStop()
    }

    // periphery:ignore:parameters grant - a capability: its type admits the caller
    package func pause(_ grant: borrowing VMGuestPause) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            vm.pause { result in
                continuation.resume(with: result)
            }
        }
    }

    /// Pauses only when the VM is running — a save's precondition, answered
    /// and acted on in one hop so no state can move in between.
    package func pauseIfRunning(_ grant: borrowing VMGuestPause) async throws -> Bool {
        guard vm.state == .running else { return false }
        try await pause(grant)
        return true
    }

    /// Resumes only when the VM is paused — the counterpart of
    /// ``pauseIfRunning(_:)``, answered and acted on in one hop so no state
    /// can move in between.
    package func resumeIfPaused(_ execution: borrowing VMGuestExecution) async throws -> Bool {
        guard vm.state == .paused else { return false }
        try await resume(execution)
        return true
    }

    // periphery:ignore:parameters execution - a capability: its type admits the caller
    package func resume(_ execution: borrowing VMGuestExecution) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            vm.resume { result in
                continuation.resume(with: result)
            }
        }
    }

    package func saveMachineState(to url: URL, _ grant: VMLiveStateCapture.SaveGrant) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            vm.saveMachineStateTo(url: url) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    package func restoreMachineState(from url: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            vm.restoreMachineStateFrom(url: url) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    // MARK: - macOS Installation

    /// Runs `VZMacOSInstaller` against this VM, reporting fractional progress
    /// through `onProgress` (called off the main actor).
    ///
    /// `VZMacOSInstaller.h` requires both
    /// `init(virtualMachine:restoringFromImageAt:)` and `install` to be called
    /// on the virtual machine's queue — this method is where Kernova satisfies
    /// that.
    // periphery:ignore:parameters execution - a capability: its type admits the caller
    func installMacOS(
        from url: URL, execution: borrowing VMGuestExecution,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let installer = VZMacOSInstaller(virtualMachine: vm, restoringFromImageAt: url)

        let observation = installer.progress.observe(\.fractionCompleted, options: [.new]) { progress, _ in
            onProgress(progress.fractionCompleted)
        }
        defer { observation.invalidate() }

        // Capture progress for the @Sendable onCancel closure (VZMacOSInstaller
        // is not Sendable).
        let installerProgress = installer.progress

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                installer.install { result in
                    continuation.resume(with: result)
                }
            }
        } onCancel: {
            installerProgress.cancel()
        }
    }

    // MARK: - Agent Listener

    /// The agent transport's listener host while it is bound.
    ///
    /// VZ holds a `VZVirtioSocketListener`'s delegate weakly and its accept
    /// method is `@optional`, so a listener whose host has been released stays
    /// bound to its port with undocumented admission behavior. The session
    /// retains the host for exactly as long as its listener is bound.
    private var agentListener: AgentListenerHost?

    /// The agent hub's transport on this session's socket device, `nil` when
    /// the VM has none.
    package nonisolated func makeAgentTransport() -> (any GuestStreamTransport)? {
        hasVirtioSocketDevice ? VZGuestStreamTransport(session: self) : nil
    }

    /// Binds the agent transport's listener, replacing whatever held its port.
    func bindAgentListener(_ host: AgentListenerHost) {
        guard let device = virtioSocketDevice() else { return }
        // Store after the bind: `setSocketListener` has already replaced the
        // prior listener, so a displaced host is never released while it is
        // still the one bound.
        host.attach(to: device)
        agentListener = host
    }

    /// Unbinds the agent transport's listener and releases its host; a no-op
    /// when none is bound.
    func unbindAgentListener() {
        guard let host = agentListener, let device = virtioSocketDevice() else { return }
        agentListener = nil
        // `host` outlives the unbind, so the delegate is released only once
        // the port it served is gone.
        host.detach(from: device)
    }

    private func virtioSocketDevice() -> VZVirtioSocketDevice? {
        guard
            let device = vm.socketDevices.first(where: { $0 is VZVirtioSocketDevice })
                as? VZVirtioSocketDevice
        else {
            Self.logger.log(.fault, "Socket-device call on a session with no VZVirtioSocketDevice")
            assertionFailure("Callers must guard on hasVirtioSocketDevice")
            return nil
        }
        return device
    }

    // MARK: - USB Devices

    /// Builds a USB device on the queue via `make` and attaches it on the XHCI
    /// controller.
    ///
    /// `make` runs on the VM's queue because VZ device objects must be built
    /// and attached there. Both hot-pluggable device kinds — a mass storage
    /// image and a passthrough accessory — differ only in its body.
    ///
    /// - Returns: The attached device's UUID.
    func attachUSBDevice(_ make: @Sendable () throws -> any VZUSBDevice) async throws -> UUID {
        let controller = try usbController()
        let device = try make()
        let uuid = device.uuid
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            controller.attach(device: device) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
        return uuid
    }

    /// Attaches the disk image at `url` as a USB mass storage device, building
    /// the device on the queue through ``attachUSBDevice(_:)``.
    package func attachMassStorage(url: URL, readOnly: Bool, uuid: UUID?) async throws -> UUID {
        try await attachUSBDevice {
            let usbConfig: VZUSBMassStorageDeviceConfiguration
            do {
                usbConfig = try ConfigurationBuilder.massStorageDevice(url: url, readOnly: readOnly, uuid: uuid)
            } catch {
                Self.logger.log(
                    .error,
                    "Failed to create disk attachment for '\(url.lastPathComponent, privacy: .public)': \(error.localizedDescription, privacy: .public)"
                )
                throw error
            }
            return VZUSBMassStorageDevice(configuration: usbConfig)
        }
    }

    /// Detaches the USB device carrying `uuid`, throwing
    /// `VMSessionError.usbDeviceNotFound` when the controller doesn't hold it.
    package func detachUSBDevice(uuid: UUID) async throws {
        let controller = try usbController()
        guard let device = controller.usbDevices.first(where: { $0.uuid == uuid }) else {
            throw VMSessionError.usbDeviceNotFound
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            controller.detach(device: device) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private func usbController() throws -> VZUSBController {
        guard let controller = vm.usbControllers.first else {
            Self.logger.log(.fault, "USB call on a session with no USB controller")
            assertionFailure("Callers must guard on hasUSBController")
            throw VMSessionError.usbControllerUnavailable
        }
        return controller
    }

    // MARK: - Network Device

    /// The VM's current network attachment, classified by `classify` on the
    /// queue so the VZ object never leaves it.
    func inspectNetworkAttachment<T: Sendable>(
        _ classify: @Sendable (VZNetworkDeviceAttachment) -> T?
    ) -> T? {
        guard let attachment = vm.networkDevices.first?.attachment else { return nil }
        return classify(attachment)
    }

    /// Builds an attachment on the queue via `make` and installs it on the
    /// VM's network device.
    ///
    /// Fire-and-forget, and `nonisolated` so callers enqueue in program order
    /// without suspending: an attachment install reports failure only
    /// asynchronously, through a later disconnect callback, so there is
    /// nothing to await. `make` returning `nil` detaches the device — the
    /// honest state when what the caller's feasibility check saw vanished
    /// before this write ran — and is delivered as the
    /// ``VMSessionEvent/networkAttachmentDisconnected(_:)`` a failed install
    /// raises.
    nonisolated func applyNetworkAttachment(_ make: @escaping @Sendable () -> VZNetworkDeviceAttachment?) {
        queue.async {
            self.assumeIsolated { session in
                guard let device = session.vm.networkDevices.first else {
                    Self.logger.log(.fault, "Network attachment install on a session with no network device")
                    assertionFailure("Callers must guard on hasNetworkDevice")
                    return
                }
                let attachment = make()
                device.attachment = attachment
                if attachment == nil {
                    session.events.handle(
                        session.id, .networkAttachmentDisconnected(NetworkAttachmentBuildFoundNothing()))
                }
            }
        }
    }

    /// Detaches the VM's network device. Same ordered fire-and-forget contract
    /// as ``applyNetworkAttachment(_:)``.
    nonisolated func detachNetworkAttachment() {
        queue.async {
            self.assumeIsolated { session in
                session.vm.networkDevices.first?.attachment = nil
            }
        }
    }

    // MARK: - Directory Sharing Device

    /// Sets the share the VM's macOS automount device carries to `share`, then
    /// runs `installed` on the queue, once the device no longer carries what
    /// it did before.
    ///
    /// The ordered fire-and-forget contract of
    /// ``applyNetworkAttachment(_:)``: the set is a property write that
    /// reports nothing.
    package nonisolated func applyDirectoryShare(
        _ share: MacOSDirectoryShare, installed: @escaping @Sendable () -> Void
    ) {
        queue.async {
            self.assumeIsolated { session in
                let tag = VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag
                guard
                    let device = session.vm.directorySharingDevices
                        .compactMap({ $0 as? VZVirtioFileSystemDevice }).first(where: { $0.tag == tag })
                else {
                    Self.logger.log(.fault, "Directory share install on a session with no automount device")
                    assertionFailure("A live share swap reaches only a VM booted with a share")
                    return
                }
                device.share = share.makeShare()
                installed()
            }
        }
    }
}

/// The disconnect ``VMSession/applyNetworkAttachment(_:)`` reports when its
/// build found nothing to install.
private struct NetworkAttachmentBuildFoundNothing: LocalizedError {
    var errorDescription: String? { "nothing could be built to install" }
}

extension VZVirtualMachine.State {
    /// Whether a VM in this state is still live: anything but
    /// `VZVirtualMachine.h`'s initial and terminal states — stopped, and the
    /// internal error a VM terminated by one is left in. A state this build
    /// doesn't know counts as live, so it is never mistaken for an end.
    var isLive: Bool {
        switch self {
        case .stopped, .error: false
        case .running, .paused, .starting, .pausing, .resuming, .stopping, .saving, .restoring: true
        @unknown default: true
        }
    }
}

// MARK: - Engine Crossing

extension VMSessionOperating {
    /// This session as the actor that owns its `VZVirtualMachine` — the one
    /// crossing from the session the core holds back to the engine's own type,
    /// for the operations whose arguments are Virtualization objects (a
    /// passthrough accessory's device, the display view's machine).
    ///
    /// `nil` for a session the engine did not make; only the engine makes the
    /// sessions a VM holds.
    package var virtualMachineSession: VMSession? { self as? VMSession }
}

// MARK: - Delegate Adapter

/// Receives `VZVirtualMachineDelegate` callbacks on the session's queue and
/// forwards them as events. Reads nothing from the VM — no isolation
/// assumption needed.
private final class VMDelegateAdapter: NSObject, VZVirtualMachineDelegate {
    private let sessionID: UUID
    private let events: VMSessionEvents

    init(sessionID: UUID, events: VMSessionEvents) {
        self.sessionID = sessionID
        self.events = events
    }

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        events.handle(sessionID, .guestDidStop)
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: any Error) {
        events.handle(sessionID, .didStopWithError(error))
    }

    func virtualMachine(
        _ virtualMachine: VZVirtualMachine, networkDevice: VZNetworkDevice,
        attachmentWasDisconnectedWithError error: any Error
    ) {
        events.handle(sessionID, .networkAttachmentDisconnected(error))
    }
}

/// Receives `VZUSBControllerDelegate` callbacks on the session's queue and
/// forwards them as events.
///
/// By the time this fires, VZ has already detached the device and dropped it
/// from `VZUSBController.usbDevices`, so the handler must not detach it again.
@available(macOS 27.0, *)
private final class VMUSBControllerDelegateAdapter: NSObject, VZUSBController.Delegate {
    private let sessionID: UUID
    private let events: VMSessionEvents

    init(sessionID: UUID, events: VMSessionEvents) {
        self.sessionID = sessionID
        self.events = events
    }

    func usbController(
        _ usbController: VZUSBController, usbPassthroughDeviceDidDisconnect device: VZUSBPassthroughDevice
    ) {
        events.handle(sessionID, .usbPassthroughDeviceDidDisconnect(device.uuid))
    }
}
