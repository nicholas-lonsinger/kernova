import Foundation
import KernovaCore
import Virtualization

/// Makes each bring-up's `VZVirtualMachine`: the one ``VMEngine`` the app
/// runs on.
@MainActor
package final class VirtualizationEngine: VMEngine {
    private let configBuilder: ConfigurationBuilder

    package init(
        vmnetNetworks: VmnetNetworkService, vmnetAttachments: VmnetAttachmentMaker,
        bridgedInterfaces: any BridgedInterfaceProviding, entitlements: EntitlementService,
        guestAgents: BundledGuestAgents
    ) {
        configBuilder = ConfigurationBuilder(
            bridgedInterfaces: bridgedInterfaces, vmnetNetworks: vmnetNetworks,
            vmnetAttachments: vmnetAttachments, entitlements: entitlements, guestAgents: guestAgents)
    }

    package func makeSession(
        from configuration: VMConfiguration, bundleURL: URL, events: VMSessionEvents
    ) async throws -> VMEngineSession {
        try await makeMachine(from: configuration, bundleURL: bundleURL, events: events).made
    }

    /// ``makeSession(from:bundleURL:events:)``, answering the session at its
    /// own type beside it — for the installer, whose run takes the machine
    /// itself.
    func makeMachine(
        from configuration: VMConfiguration, bundleURL: URL, events: VMSessionEvents
    ) async throws -> (session: VMSession, made: VMEngineSession) {
        let result = try await configBuilder.build(from: configuration, bundleURL: bundleURL)
        try await VMBackingFileRelease.wait(
            for: result.configuration.writableBackingFiles, ofVMNamed: configuration.name, bundleURL: bundleURL)
        // Read before the send: region analysis treats `result` as one value,
        // so no field of it is readable once `configuration` is sent.
        let products = result.products
        let recovery = result.attachmentRecovery
        let session = await VMSession.make(configuration: result.configuration, events: events)
        var network: VMEngineNetwork?
        if configuration.networkEnabled, session.hasNetworkDevice {
            let networks = products.vmnetNetworks
            let initialPlan = await session.inspectNetworkAttachment { attachment in
                VZNetworkDeviceHandle.plan(of: attachment, in: networks)
            }
            network = VMEngineNetwork(
                device: VZNetworkDeviceHandle(
                    session: session, initialPlan: initialPlan, vmnetNetworks: networks,
                    vmnetAttachments: recovery.vmnetAttachments),
                linkObserver: HostNetworkLinkObserver(),
                interfaces: recovery.bridgedInterfaces, entitlements: recovery.entitlements)
        }
        return (session, VMEngineSession(session: session, products: products, network: network))
    }
}
