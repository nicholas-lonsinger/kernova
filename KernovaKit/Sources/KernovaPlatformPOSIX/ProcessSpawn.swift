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

#if os(Linux)
import CKernovaShims
#endif
import KernovaSynchronization

/// A program to start as a child of this process: its arguments, found by `PATH` or named by path, run with this
/// process's environment and `environment` over it, its standard streams as asked, and descriptors of this process
/// passed under the numbers it reads them by. Nothing else of this process's is inherited that is close-on-exec, and on
/// Darwin nothing else at all (`POSIX_SPAWN_CLOEXEC_DEFAULT`).
public struct ProcessSpawn: Sendable {
    /// Where the child's standard input reads from.
    public enum Input: Sendable {
        /// This process's own.
        case inherited
        /// `/dev/null`.
        case discarded
    }

    /// Where a standard output stream of the child's writes to.
    public enum Output: Sendable {
        /// This process's own.
        case inherited
        /// `/dev/null`.
        case discarded
        /// A pipe this process reads through ``SpawnedProcess/readCaptured(limit:)``; one stream at most.
        case captured
    }

    /// The program and its arguments, the program first.
    var arguments: [String]
    /// Whether the program is found by `PATH`, as `posix_spawnp` finds it, rather than named by path.
    var searchesPath: Bool
    /// Variables set in the child's environment over this process's.
    public var environment: [String: String]
    /// Standard input.
    public var input: Input
    /// Standard output.
    public var output: Output
    /// Standard error.
    public var error: Output
    /// Descriptors of this process the child reads under other numbers: each `descriptor` as `number`, which must
    /// differ from it.
    public var passing: [(descriptor: Int32, number: Int32)]

    /// A spawn of `arguments`, its streams this process's own until set.
    public init(_ arguments: [String], searchesPath: Bool = true) {
        precondition(!arguments.isEmpty, "a spawn names a program")
        self.arguments = arguments
        self.searchesPath = searchesPath
        environment = [:]
        input = .inherited
        output = .inherited
        error = .inherited
        passing = []
    }

    /// Starts the child; throws the error number that kept it from starting.
    public func start() throws(SpawnFailure) -> SpawnedProcess {
        precondition(!(output == .captured && error == .captured), "one stream at most is captured")
        precondition(passing.allSatisfy { $0.descriptor != $0.number }, "a passed descriptor keeps its number")
        var pipeEnds: [Int32] = [-1, -1]
        let captures = output == .captured || error == .captured
        if captures {
            #if canImport(Darwin)
            // Darwin declares no `pipe2`: a child another API starts before the flag is set can inherit the pipe,
            // though no ProcessSpawn child can, each spawned with `POSIX_SPAWN_CLOEXEC_DEFAULT`.
            guard pipe(&pipeEnds) == 0 else { throw SpawnFailure(number: errno) }
            for end in pipeEnds { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
            #else
            guard kernova_pipe_close_on_exec(&pipeEnds) == 0 else { throw SpawnFailure(number: errno) }
            #endif
        }
        var actions = Self.emptyFileActions()
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes = Self.emptyAttributes()
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        #if canImport(Darwin)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        for (inherited, number) in [
            (input == .inherited, Int32(0)), (output == .inherited, 1), (error == .inherited, 2),
        ]
        where inherited {
            posix_spawn_file_actions_addinherit_np(&actions, number)
        }
        #endif
        if input == .discarded { posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0) }
        for (stream, number) in [(output, Int32(1)), (error, Int32(2))] {
            switch stream {
            case .inherited: break
            case .discarded: posix_spawn_file_actions_addopen(&actions, number, "/dev/null", O_WRONLY, 0)
            case .captured: posix_spawn_file_actions_adddup2(&actions, pipeEnds[1], number)
            }
        }
        for (descriptor, number) in passing {
            posix_spawn_file_actions_adddup2(&actions, descriptor, number)
        }
        var variables = ProcessInfo.processInfo.environment
        for (name, value) in environment { variables[name] = value }
        let argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = variables.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid = pid_t()
        let started = argv.withUnsafeBufferPointer { argvBuffer in
            envp.withUnsafeBufferPointer { envpBuffer -> Int32 in
                guard let argvBase = argvBuffer.baseAddress, let envpBase = envpBuffer.baseAddress else {
                    return EINVAL
                }
                return searchesPath
                    ? posix_spawnp(&pid, arguments[0], &actions, &attributes, argvBase, envpBase)
                    : posix_spawn(&pid, arguments[0], &actions, &attributes, argvBase, envpBase)
            }
        }
        if captures { close(pipeEnds[1]) }
        guard started == 0 else {
            if captures { close(pipeEnds[0]) }
            throw SpawnFailure(number: started)
        }
        return SpawnedProcess(pid: pid, captured: captures ? pipeEnds[0] : nil)
    }

    #if canImport(Darwin)
    /// Darwin's `posix_spawn_file_actions_t` is a pointer, which `posix_spawn_file_actions_init` fills.
    private static func emptyFileActions() -> posix_spawn_file_actions_t? { nil }
    /// Darwin's `posix_spawnattr_t` is a pointer, which `posix_spawnattr_init` fills.
    private static func emptyAttributes() -> posix_spawnattr_t? { nil }
    #else
    private static func emptyFileActions() -> posix_spawn_file_actions_t { posix_spawn_file_actions_t() }
    private static func emptyAttributes() -> posix_spawnattr_t { posix_spawnattr_t() }
    #endif
}

/// Why a child did not start: the error number `posix_spawn` or `pipe` returned.
public struct SpawnFailure: Error, Equatable, Sendable {
    /// The `errno` value.
    public let number: Int32
}

/// A child ``ProcessSpawn`` started.
public final class SpawnedProcess: Sendable {
    /// How a child ended.
    public enum Termination: Equatable, Sendable {
        /// It exited with this status.
        case exited(Int32)
        /// This signal ended it.
        case signaled(Int32)
    }

    /// The child's process ID.
    let pid: pid_t
    /// The read end of the captured stream's pipe, until it is read or this goes.
    private let captured: Locked<Int32?>

    fileprivate init(pid: pid_t, captured: Int32?) {
        self.pid = pid
        self.captured = Locked(captured)
    }

    deinit {
        if let descriptor = captured.withLock({ $0 }) { close(descriptor) }
    }

    /// What the child wrote to its captured stream, read until the stream ends — every holder of its write end has
    /// closed it — keeping the first `limit` bytes; nothing when no stream is captured or it was read already.
    public func readCaptured(limit: Int = .max) -> [UInt8] {
        guard
            let descriptor = captured.withLock({ held -> Int32? in
                defer { held = nil }
                return held
            })
        else { return [] }
        defer { close(descriptor) }
        var kept: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return kept }
            kept += buffer[0..<min(count, max(limit - kept.count, 0))]
        }
    }

    /// Waits for the child to end; nil when it cannot be waited for, as when it was waited for already.
    public func wait() -> Termination? {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            guard errno == EINTR else { return nil }
        }
        let signal = status & 0x7F
        return signal == 0 ? .exited((status >> 8) & 0xFF) : .signaled(signal)
    }

    /// Sends the child `signal`.
    public func send(_ signal: Int32) {
        kill(pid, signal)
    }
}
#endif
