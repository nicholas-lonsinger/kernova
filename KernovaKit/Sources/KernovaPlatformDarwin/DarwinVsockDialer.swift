#if os(macOS)
import Darwin
import Dispatch
import KernovaAgentCore
import KernovaAgentRuntime
import KernovaPlatformPOSIX
import KernovaWire

/// Dials the host over vsock from a macOS guest: ``DarwinVsockConnect``'s bounded connect on the protocol's
/// port, run on the dialer's own queue, handed on as a `POSIXByteStream` once it completes.
public struct DarwinVsockDialer: TransportDialer {
    /// The label the connect's parked-attempt budget is kept under.
    static let label = "agent"

    private let port: UInt32
    private let queue = DispatchQueue(label: "app.kernova.vsock-dial")

    /// A dialer for the host's `port`.
    public init(port: UInt32 = WireConstants.vsockPort) {
        self.port = port
    }

    /// Connects on the dialer's queue, completing there.
    public func dial(_ completion: @escaping @Sendable (Result<any ByteStream, DialFailure>) -> Void) {
        queue.async { [port] in
            switch DarwinVsockConnect.connect(port: port, label: Self.label) {
            case .failure(.permanent): completion(.failure(.permanent))
            case .failure(.transient): completion(.failure(.transient))
            case .success(let descriptor):
                do throws(ByteStreamError) {
                    // Blocking sends, because a non-blocking AF_VSOCK send in a macOS guest older than 26.4
                    // that outruns the host's credit frees up to 64 KiB of its data and still counts it sent
                    // (xnu-11417.140.69: `vsock_send` frees the chunk with EWOULDBLOCK, `sendit` hides the
                    // error after a partial copy). The blocking send waits for the credit in `vsock_send`.
                    // Apple's rdar://152542875; fixed in xnu-12377.101.15, macOS 26.4. Issue #2174 holds
                    // this until every macOS the agent supports has the fix; deleting it is this argument,
                    // `POSIXByteStream.SendMode.blocking` and `BlockingSender`.
                    completion(.success(try POSIXByteStream(adopting: descriptor, sends: .blocking)))
                } catch {
                    close(descriptor)
                    completion(.failure(.transient))
                }
            }
        }
    }
}
#endif
