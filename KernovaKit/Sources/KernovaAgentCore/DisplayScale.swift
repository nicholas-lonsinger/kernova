#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaWire

// MARK: - Peer

/// The peer's side of DISPLAY_SCALE: each scale the host's policy states, emitted once as it changes.
package struct DisplayScaleReceiver: FeatureMachine {
    private let availability: Availability<NoParams>
    /// The scale last emitted.
    private var emitted: UInt32?
    private(set) var outbox: [PeerRoleEffect] = []

    /// A receiver; `availability` is absent when the shell applies no scale.
    init(availability: Availability<NoParams>) {
        self.availability = availability
    }

    /// The `DisplayScaleCapability` advert, or the absence.
    package var localAdvert: LocalAdvert {
        FeatureDescriptor.displayScale.advert(Availability(availability) { _ in Data() })
    }

    package func nextDeadline(on clock: JudgedClock) -> CoreInstant? { nil }

    package mutating func takeOutputs() -> (
        effects: [PeerRoleEffect], events: [PeerRoleEvent], diagnostics: [Diagnostic], advertChanged: Bool
    ) {
        defer { outbox.removeAll() }
        return (outbox, [], [], false)
    }

    /// Handles a connection event.
    package mutating func handle(_ event: FeatureEvent, connection: inout Connection) {
        switch event {
        case .policyChanged, .usabilityChanged:
            guard connection.usability(.displayScale).isAvailable,
                let policy = connection.currentPolicy.flatMap(DisplayScalePolicyValue.init),
                policy.scale != emitted
            else { return }
            emitted = policy.scale
            outbox.append(.applyDisplayScale(policy.scale))
        case .sessionEstablished, .opened, .message, .data, .remoteEnded, .writable, .streamClosed, .deadline,
            .slotFreed:
            break
        }
    }
}

// MARK: - Host

/// The host's side of DISPLAY_SCALE, which states the scale in the policy alone.
package struct DisplayScaleAdvertiser: FeatureMachine {
    /// An advertiser for one connection.
    init() {}

    /// The host advertises DISPLAY_SCALE available.
    package var localAdvert: LocalAdvert {
        FeatureDescriptor.displayScale.advert(.available(Kernova_V2_DisplayScaleCapability().encoded))
    }

    package func nextDeadline(on clock: JudgedClock) -> CoreInstant? { nil }

    package mutating func takeOutputs() -> (
        effects: [HostRoleEffect], events: [HostRoleEvent], diagnostics: [Diagnostic], advertChanged: Bool
    ) {
        ([], [], [], false)
    }

    package mutating func handle(_ event: FeatureEvent, connection: inout Connection) {}
}
