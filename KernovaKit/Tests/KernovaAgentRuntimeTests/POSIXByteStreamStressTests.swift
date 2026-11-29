#if canImport(Darwin) || os(Linux)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import Dispatch
import KernovaAgentRuntime
import KernovaPlatformPOSIX
import Testing

/// Records into `freed` when it is deinitialized.
private final class FreedProbe: Sendable {
    let freed: Recorder<Int>

    init(_ freed: Recorder<Int>) {
        self.freed = freed
    }

    deinit { freed.record(1) }
}

/// A started stream that reads to the end, calling `readMore()` after every `.received`.
private final class DrainedStream: Sendable {
    let queue = DispatchQueue(label: "app.kernova.tests.posix.drained")
    let stream: POSIXByteStream
    let receipts = Recorder<Int>()
    let ends = Recorder<ByteStreamEvent>()
    let released = Recorder<Int>()
    /// Records once the stream is freed: its `released` closure, which only the stream holds, holds the probe.
    let freed = Recorder<Int>()

    init(adopting descriptor: Int32, sends: POSIXByteStream.SendMode) throws {
        let (released, probe) = (released, FreedProbe(freed))
        stream = try POSIXByteStream(adopting: descriptor, sends: sends) {
            _ = probe
            released.record(1)
        }
        let (stream, receipts, ends) = (stream, receipts, ends)
        stream.start(on: queue) { event in
            switch event {
            case .received(let data):
                receipts.record(data.count)
                stream.readMore()
            case .ended:
                ends.record(event)
            }
        }
    }
}

/// Runs `work` on a queue of its own: a block that blocks in a socket call never holds a thread another stream's
/// queue needs, as a block on a global queue may where the root queue's pool is bounded.
private func onOwnQueue(_ work: @escaping @Sendable () -> Void) {
    DispatchQueue(label: "app.kernova.tests.posix.blocking").async(execute: work)
}

/// Sends `bytes` with the platform's no-SIGPIPE spelling, so a far side the stream shut down fails with `EPIPE`.
private func sendNoSignal(_ descriptor: Int32, _ bytes: [UInt8]) -> Int {
    #if canImport(Darwin)
    bytes.withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, 0) }
    #else
    bytes.withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
    #endif
}

extension SocketTests {
    @Suite("POSIX byte stream under load")
    struct POSIXByteStreamStressTests {
        @Test(
            """
            640 streams with far-side traffic and a pending write, shut down twice from another thread, each \
            deliver one .ended, never EBADF, release once, and are freed
            """,
            .timeLimit(.minutes(2)), arguments: [POSIXByteStream.SendMode.nonBlocking, .blocking])
        func shutdownChurn(sends: POSIXByteStream.SendMode) async throws {
            for round in 0..<40 {
                let freed = try await withThrowingTaskGroup(of: Void.self) { group in
                    var freed: [Recorder<Int>] = []
                    for lane in 0..<16 {
                        let (local, far) = try RawSocket.pair(sendBuffer: 4_096)
                        #if canImport(Darwin)
                        var on: Int32 = 1
                        _ = setsockopt(far, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                        #endif
                        let drained = try DrainedStream(adopting: local, sends: sends)
                        freed.append(drained.freed)
                        group.addTask {
                            // Sends until the stream's shutdown makes a send fail; `far` closes only after.
                            let senderDone = Recorder<Int>()
                            onOwnQueue {
                                let bytes = [UInt8](repeating: 7, count: 512)
                                while sendNoSignal(far, bytes) > 0 {}
                                senderDone.record(1)
                            }
                            // 200 KB into a 4 KiB buffer the far side never reads stays pending; a blocking
                            // stream's send waits in the kernel until the shutdown ends it.
                            let writeDone = Recorder<ByteStreamError?>()
                            drained.queue.async { [stream = drained.stream] in
                                stream.write([Data(count: 200_000)]) { writeDone.record($0) }
                            }
                            // Each lane shuts down after a different amount of traffic, so the shutdowns land
                            // at varied points among the reads and the pending write.
                            let threshold = (round * 31 + lane * 17) % 400 * 10
                            var receipts = drained.receipts.waiter()
                            var received = 0
                            while received < threshold { received += try await receipts.next { _ in true } }
                            onOwnQueue {
                                drained.stream.shutdown()
                                drained.stream.shutdown()
                            }
                            var released = drained.released.waiter()
                            _ = try await released.next { _ in true }
                            var written = writeDone.waiter()
                            let writeError = try await written.next { _ in true }
                            #expect(writeError == .shutDown || writeError == nil)
                            var sent = senderDone.waiter()
                            _ = try await sent.next { _ in true }
                            close(far)
                            // Anything delivered after the release would already be on the start queue.
                            try await flush(drained.queue)
                            let ends = drained.ends.elements
                            #expect(ends.count == 1)
                            #expect(!ends.contains(.ended(.failed(.system(EBADF)))))
                            #expect(drained.released.elements.count == 1)
                        }
                    }
                    try await group.waitForAll()
                    return freed
                }
                // Nothing outside a stream holds it now, so only a cycle through its own state keeps it.
                for stream in freed {
                    var waiter = stream.waiter()
                    _ = try await waiter.next { _ in true }
                }
            }
        }
    }
}
#endif
