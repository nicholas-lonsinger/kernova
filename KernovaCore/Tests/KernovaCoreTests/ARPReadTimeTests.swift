import Foundation
import Testing

@testable import KernovaCore

/// ``ARPReadTime/lastHeard(expiry:)`` against XNU's own arithmetic (xnu-12377,
/// bsd/netinet/in_arp.c `arp_ip_handle_input`, bsd/net/rtsock.c
/// `rt_getmetrics`, bsd/kern/uipc_domain.c `net_update_uptime_with_time`),
/// simulated in microseconds across the sub-second phases that decide its
/// roundings.
@Suite("ARP read time")
struct ARPReadTimeTests {
    /// `net_update_uptime_with_time`: whole seconds of `microseconds`, plus one
    /// past half a second.
    private static func netUptime(_ microseconds: Int64) -> Int {
        let seconds = Int(microseconds / 1_000_000)
        return microseconds % 1_000_000 > 500_000 ? seconds + 1 : seconds
    }

    /// Sub-second phases: a grid, and both sides of every rounding edge.
    private static let phases: [Int64] =
        Array(stride(from: Int64(0), to: 1_000_000, by: 62_500)) + [
            1, 499_999, 500_000, 500_001, 999_999,
        ]

    @Test(
        "The instant an entry dates to is never after the frame that set it, and at most 3 s before it",
        arguments: [1200, 60])
    func lastHeardBracketsTheFrame(lifetime: Int) {
        let origin = SuspendingClock.Instant.now
        // A calendar near today's, so the conversion runs at the magnitude
        // Unix time has.
        let epoch: Int64 = 1_790_000_000 * 1_000_000
        for framePhase in Self.phases {
            let frame = 5_000 * 1_000_000 + framePhase
            for readPhase in Self.phases {
                for wholeSeconds in [Int64(0), 1, 7, 600] {
                    let read = frame + wholeSeconds * 1_000_000 + readPhase
                    for calendarPhase in Self.phases {
                        let calendar = epoch + read / 1_000_000 * 1_000_000 + calendarPhase
                        // `arp_ip_handle_input`, then `rt_getmetrics` at the read.
                        let stored = Self.netUptime(frame) + lifetime
                        let expiry = Int(calendar / 1_000_000) - Self.netUptime(read) + stored
                        let time = ARPReadTime(
                            lifetime: lifetime, uptime: origin.advanced(by: .microseconds(read)),
                            calendar: Double(calendar) / 1_000_000)

                        let heard = time.lastHeard(expiry: expiry)

                        let heardAt = origin.advanced(by: .microseconds(frame))
                        #expect(
                            heard <= heardAt,
                            "frame \(frame) µs, read \(read) µs, calendar \(calendar) µs")
                        #expect(
                            heard > heardAt.advanced(by: .seconds(-3)),
                            "frame \(frame) µs, read \(read) µs, calendar \(calendar) µs")
                    }
                }
            }
        }
    }
}
