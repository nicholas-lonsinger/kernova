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

// Apple's Dispatch marks its source protocols `Sendable`; swift-corelibs-libdispatch does not.
@preconcurrency import Dispatch
import KernovaPlatformPOSIX
import KernovaSynchronization

/// Runs a staged agent's `self-test`, which only a binary that executes on this system and reads its own
/// identity passes.
public enum SelfTest {
    /// How a run ended.
    public enum Outcome: Equatable, Sendable {
        /// It exited 0 within the limit.
        case passed
        /// It exited with this nonzero status.
        case exited(Int32)
        /// A signal ended it.
        case signaled(Int32)
        /// It was still running at the limit, and was killed.
        case timedOut
        /// It could not be started; the error number says why.
        case couldNotStart(Int32)
    }

    /// How long a self-test may take.
    public static let limit = DispatchTimeInterval.seconds(10)

    /// Runs `executable self-test`, its output discarded, killing it at `limit`.
    public static func run(_ executable: String, limit: DispatchTimeInterval = limit) -> Outcome {
        var spawn = ProcessSpawn([executable, "self-test"], searchesPath: false)
        spawn.input = .discarded
        spawn.output = .discarded
        spawn.error = .discarded
        let child: SpawnedProcess
        do {
            child = try spawn.start()
        } catch {
            return .couldNotStart(error.number)
        }

        let ended = Locked<SpawnedProcess.Termination?>(nil)
        let exited = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let termination = child.wait()
            ended.withLock { $0 = termination }
            exited.signal()
        }
        guard exited.wait(timeout: .now() + limit) == .success else {
            child.send(SIGKILL)
            exited.wait()
            return .timedOut
        }
        switch ended.withLock({ $0 }) {
        case .exited(0): return .passed
        case .exited(let code): return .exited(code)
        case .signaled(let signal): return .signaled(signal)
        case nil: return .couldNotStart(ECHILD)
        }
    }
}
#endif
