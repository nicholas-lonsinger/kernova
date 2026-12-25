import Foundation

/// The VM's half of a bring-up: taking the machine the engine made as the
/// session the bring-up holding this VM runs.
extension VMInstance {
    /// Adopts `made`'s pipes and media, binds its session to the bring-up
    /// holding this VM through `attempt` (``VMActivity/beginSession(_:_:)``),
    /// and starts the attachment recovery, serial and agent-transport plumbing
    /// that rides it, answering the session.
    ///
    /// The whole of what every boot path does between the engine making a
    /// machine and telling it to run, so a cold boot, a restore and an install
    /// cannot drift apart.
    @discardableResult
    package func attachSession(
        _ attempt: consuming VMSessionAttempt, _ made: VMEngineSession
    ) -> any VMSessionOperating {
        adoptBuildProducts(attempt, made.products)
        let context = beginSession(attempt, made.session)
        if let network = made.network {
            context.networkAttachmentCoordinator = NetworkAttachmentCoordinator(
                vmName: name,
                device: network.device,
                interfaces: network.interfaces,
                linkObserver: network.linkObserver,
                vmnetNetworks: made.products.vmnetNetworks,
                entitlements: network.entitlements,
                isEligible: { [weak self] in self?.reconcilesNetworkAttachment ?? false },
                choice: { [weak self] in self?.configuration.networkChoice },
                onAttachmentChange: { [weak self, weak context] state in
                    guard let context else { return }
                    self?.networkAttachmentReported(state, on: context)
                })
        }
        startSerialReading()
        attachSessionAgentTransport()
        return made.session
    }
}
