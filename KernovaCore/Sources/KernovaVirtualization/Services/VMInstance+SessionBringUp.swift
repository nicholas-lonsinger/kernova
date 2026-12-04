import Foundation
import KernovaCore
import Virtualization

/// The engine's half of a bring-up: creating the `VZVirtualMachine` a built
/// configuration describes and handing its session to the VM to hold.
extension VMInstance {
    /// Brings a built configuration all the way up: waits until the files it
    /// writes are free of another process's lock
    /// (``VMBackingFileRelease``), adopts its pipes and media, creates the
    /// `VZVirtualMachine`, and starts the serial and agent-transport plumbing
    /// that rides it.
    ///
    /// The whole of what every boot path does between building a configuration
    /// and telling VZ to run, so a cold boot, a restore and an install cannot
    /// drift apart.
    ///
    /// - Throws: ``VirtualizationError/fileLockHeld(label:)`` when a lock
    ///   outlasts the wait, or `CancellationError` when the task is cancelled
    ///   during it, with nothing adopted either way.
    func bringUpSession(
        _ attempt: consuming VMSessionAttempt, with result: sending ConfigurationBuilder.BuildResult
    ) async throws -> VMSession {
        try await VMBackingFileRelease.wait(
            for: result.configuration.writableBackingFiles, ofVMNamed: name, bundleURL: bundleURL)
        adoptBuildProducts(attempt, result.products)
        let session = await attachSession(attempt, from: result)
        startSerialReading()
        attachSessionAgentTransport()
        return session
    }

    /// Creates the VM `result` describes on its own queue, binds its session to
    /// the bring-up holding this VM through `attempt`
    /// (``VMActivity/beginSession(_:_:)``), and builds the network-attachment
    /// coordinator for network-enabled configurations.
    func attachSession(
        _ attempt: consuming VMSessionAttempt, from result: sending ConfigurationBuilder.BuildResult
    ) async -> VMSession {
        // Read before the send: region analysis treats `result` as one value,
        // so no field of it is readable once `configuration` is sent.
        let networks = result.products.vmnetNetworks
        let recovery = result.attachmentRecovery
        let session = await VMSession.make(configuration: result.configuration, events: makeSessionEvents())
        let sessionContext = beginSession(attempt, session)
        await setupNetworkAttachmentCoordinator(
            for: session, in: sessionContext, networks: networks, recovery: recovery)
        return session
    }

    /// Builds this session's attachment-recovery coordinator, replacing any
    /// prior one.
    private func setupNetworkAttachmentCoordinator(
        for session: VMSession, in context: VMSessionContext,
        networks: VmnetSessionNetworks, recovery: ConfigurationBuilder.AttachmentRecoverySources
    ) async {
        context.networkAttachmentCoordinator?.stop()
        context.networkAttachmentCoordinator = nil
        context.networkAttachment = nil
        guard configuration.networkEnabled, session.hasNetworkDevice else { return }
        let initialPlan = await session.inspectNetworkAttachment { attachment in
            VZNetworkDeviceHandle.plan(of: attachment, in: networks)
        }
        guard self.session === session else { return }
        context.networkAttachmentCoordinator = NetworkAttachmentCoordinator(
            vmName: name,
            device: VZNetworkDeviceHandle(
                session: session, initialPlan: initialPlan, vmnetNetworks: networks,
                vmnetAttachments: recovery.vmnetAttachments),
            interfaces: recovery.bridgedInterfaces,
            linkObserver: HostNetworkLinkObserver(),
            vmnetNetworks: networks,
            entitlements: recovery.entitlements,
            isEligible: { [weak self] in self?.reconcilesNetworkAttachment ?? false },
            choice: { [weak self] in self?.configuration.networkChoice },
            onAttachmentChange: { [weak self, weak context] state in
                guard let context else { return }
                self?.networkAttachmentReported(state, on: context)
            })
    }
}
