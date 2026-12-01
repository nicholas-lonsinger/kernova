#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaAgentCore
import KernovaWire
import Testing

extension CoreUnits {
    @Suite("HostConnectionState")
    struct HostConnectionStateUnitTests {
        static let closures: [ConnectionClosure] = [
            .closedLocally(WireError(.shuttingDown)), .closedByPeer(WireError(.shuttingDown)), .transportLost,
            .notThisProtocol,
        ]

        @Test("However the connection ends, the peer is connecting again", arguments: closures)
        func closedReconnects(_ closure: ConnectionClosure) {
            #expect(HostConnectionState.connected.after(.closed(closure)) == .connecting)
        }
    }
}
