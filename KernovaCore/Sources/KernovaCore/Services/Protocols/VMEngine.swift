import Foundation
import KernovaCommandModel

/// The Virtualization half of a bring-up: making the machine a configuration
/// describes.
///
/// Everything a lifecycle operation does besides — the order of a start, a
/// revert, a capture — is ``VirtualizationService``'s, over the session this
/// answers.
@MainActor
package protocol VMEngine {
    /// Builds `configuration` for the bundle at `bundleURL` and creates its
    /// machine once no other process holds a lock on a file it writes,
    /// answering the machine's session, which delivers into `events`.
    ///
    /// - Throws: A configuration build's error;
    ///   ``VirtualizationError/fileLockHeld(label:)`` when a lock outlasts the
    ///   wait, or `CancellationError` when the task is cancelled during it.
    func makeSession(
        from configuration: VMConfiguration, bundleURL: URL, events: VMSessionEvents
    ) async throws -> VMEngineSession
}

/// A machine the engine made, not yet started: its session, and what its
/// configuration build produced beside it.
@MainActor
package struct VMEngineSession {
    package let session: any VMSessionOperating
    package let products: VMSessionBuildProducts
    /// The machine's network device, `nil` when it has none or its
    /// configuration has networking off.
    package let network: VMEngineNetwork?

    package init(
        session: any VMSessionOperating, products: VMSessionBuildProducts, network: VMEngineNetwork?
    ) {
        self.session = session
        self.products = products
        self.network = network
    }
}

/// A machine's network device with the sources its attachment was built
/// from, which the session's attachment recovery acts by.
@MainActor
package struct VMEngineNetwork {
    package let device: any NetworkDeviceControlling
    package let linkObserver: any NetworkLinkObserving
    /// The host state the bridged interface was chosen from.
    package let interfaces: any BridgedInterfaceProviding
    /// The answer the network attachment was chosen by.
    package let entitlements: EntitlementService

    package init(
        device: any NetworkDeviceControlling, linkObserver: any NetworkLinkObserving,
        interfaces: any BridgedInterfaceProviding, entitlements: EntitlementService
    ) {
        self.device = device
        self.linkObserver = linkObserver
        self.interfaces = interfaces
        self.entitlements = entitlements
    }
}

/// What a boot from the guest's disks asks of its machine.
package struct VMGuestBoot: Sendable {
    /// Whether the guest comes up in Recovery, which only a macOS guest does.
    package let recovery: Bool
    package let guestOS: VMGuestOS
    /// The macOS account the boot creates inside the guest.
    package let provisioning: GuestProvisioningCredentials?

    package init(recovery: Bool, guestOS: VMGuestOS, provisioning: GuestProvisioningCredentials?) {
        self.recovery = recovery
        self.guestOS = guestOS
        self.provisioning = provisioning
    }
}
