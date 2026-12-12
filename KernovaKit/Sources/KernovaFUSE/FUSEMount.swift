#if os(Linux)
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

// swift-corelibs-libdispatch does not mark `DispatchQueue` `Sendable`.
@preconcurrency import Dispatch
import CKernovaShims
import KernovaAgentRuntime
import KernovaFileTree
import KernovaLogging
import KernovaPlatformPOSIX
import KernovaStaging
import KernovaSynchronization

#if canImport(Glibc)
private let systemWrite = Glibc.write
private let systemClose = Glibc.close
private let streamSocket = Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue)
#else
private let systemWrite = Musl.write
private let systemClose = Musl.close
private let streamSocket = SOCK_STREAM | SOCK_CLOEXEC
#endif

/// A read-only ``FUSEFileSystem`` mounted for this process's user, without privilege, through the setuid
/// `fusermount3`, and served from one serial queue until ``close(then:)`` or until something else unmounts it.
///
/// It is mounted in a directory of this process's own under a parent several processes share (a
/// ``ProcessStagingRoot``), so no path into it is ever another process's; a mount an exited process left, which
/// nothing serves, is unmounted when the next one mounts.
public final class FUSEMount: Sendable {
    /// Where the filesystem is mounted.
    private let mountpoint: String

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "FUSE")
    /// `ro`, and `noexec` beside the `nosuid,nodev` `fusermount3` always adds; the kernel checks permissions by
    /// the modes the filesystem gives (`mount.fuse3(8)`).
    private static let options = "ro,nosuid,nodev,noexec,default_permissions,fsname=kernova-agent,subtype=kernova"
    /// How long the kernel's `FUSE_INIT`, which it queues as the mount is made, may take to read.
    private static let initDeadlineMilliseconds: Int32 = 10_000

    private let root: ProcessStagingRoot
    private let descriptor: Int32
    private let queue = DispatchQueue(label: "app.kernova.fuse")
    private let state: Locked<State>
    private let ended: @Sendable () -> Void

    private struct State: Sendable {
        var fileSystem: FUSEFileSystem<POSIXTreeFileSystem>
        /// How each standing offer's items are pulled.
        var pulls: [[UInt8]: Pull] = [:]
        /// The pull of each item the filesystem asked for and has not let go of, and its attempt.
        var holds: [FUSEItem: (attempt: UInt64, pull: any FUSEPull)] = [:]
        /// The device's wait, held until the device stops: whichever of a close and the device's end takes it
        /// closes the descriptor, once its last read is done.
        var registration: SocketReadiness.Registration?
        /// The device is no longer read: closed, or unmounted from outside.
        var stopped = false
    }

    /// What pulls a registration's item: called with the item's index, the modification time a file's pull is held to
    /// when an earlier one read one, and what hears the pull; it returns the hold on the pull.
    public typealias Pull = @Sendable (_ index: Int, _ version: FileTime?, _ events: FUSEPullEvents) -> any FUSEPull

    /// Mounts an empty filesystem in a directory of this process's own under `parent`, once its `FUSE_INIT` is
    /// answered; `ended` hears once that the mount went other than by ``close(then:)``.
    public static func mount(
        under parent: URL, ended: @escaping @Sendable () -> Void
    ) throws(FUSEMountFailure) -> FUSEMount {
        ProcessStagingRoot.reclaimAbandonedRoots(under: parent, retiring: MountRetirement())
        let root = ProcessStagingRoot(parent: parent)
        let directory = root.url.appendingPathComponent("mount", isDirectory: true)
        do {
            try root.createDirectory(at: directory)
        } catch {
            throw FUSEMountFailure(.mountpointUnavailable, "\(directory.path): \(error)")
        }
        let mountpoint = directory.path
        let descriptor: Int32
        do throws(FUSEMountFailure) {
            descriptor = try handshake(mountpoint)
        } catch {
            root.remove()
            throw error
        }
        do throws(FUSEMountFailure) {
            let reply = try initialize(descriptor)
            logger.log(
                .notice,
                "Mounted a FUSE filesystem at \(mountpoint, privacy: .public): protocol 7.\(reply.minor, privacy: .public), \(reply.maxPages, privacy: .public) pages a read"
            )
        } catch {
            close(descriptor)
            unmount(mountpoint)
            root.remove()
            throw error
        }
        let mount = FUSEMount(mountpoint: mountpoint, root: root, descriptor: descriptor, ended: ended)
        do throws(ByteStreamError) {
            try mount.serve()
        } catch {
            close(descriptor)
            unmount(mountpoint)
            root.remove()
            throw FUSEMountFailure(.handshakeFailed, "cannot wait for the device: \(error)")
        }
        return mount
    }

    private init(
        mountpoint: String, root: ProcessStagingRoot, descriptor: Int32, ended: @escaping @Sendable () -> Void
    ) {
        self.mountpoint = mountpoint
        self.root = root
        self.descriptor = descriptor
        self.ended = ended
        let now = Self.now()
        state = Locked(
            State(
                fileSystem: FUSEFileSystem(content: POSIXTreeFileSystem(), uid: getuid(), gid: getgid(), mounted: now)))
    }

    /// Publishes `items` under `offer`, each pulled through `pull`, and returns the registration holding them, with
    /// each item's absolute path; nil once the filesystem has ended, or while `offer` stands. The filesystem serves
    /// them before this returns: it takes the lock every request is handled under, never the device's queue.
    public func publish(offer: [UInt8], items: [FUSEPublishedItem], pull: @escaping Pull) -> FUSERegistration? {
        let now = Self.now()
        let prefix = Array(mountpoint.utf8) + [0x2F]
        return state.withLock { state in
            guard let registration = state.fileSystem.publish(offer: offer, items: items, at: now) else { return nil }
            state.pulls[offer] = pull
            return FUSERegistration(offer: offer, paths: registration.paths.map { prefix + $0 })
        }
    }

    /// Drops `registration`: new lookups of its offer fail, what of it waits on a pull fails, and every pull of it
    /// is let go, what each landed with it.
    public func withdraw(_ registration: FUSERegistration) {
        queue.async { [self] in
            let released = state.withLock { state in
                state.pulls[registration.offer] = nil
                return Self.takeHolds(of: { $0.offer == registration.offer }, from: &state)
            }
            apply { $0.fileSystem.handle(.withdraw(registration)) }
            for pull in released { pull.release() }
        }
    }

    /// Takes from `state` the hold on every pull of an item `matching` says.
    private static func takeHolds(of matching: (FUSEItem) -> Bool, from state: inout State) -> [any FUSEPull] {
        let taken = state.holds.filter { matching($0.key) }
        for item in taken.keys { state.holds[item] = nil }
        return taken.values.map(\.pull)
    }

    /// Fails every request held, unmounts lazily so the path goes at once, stops reading and closes the device —
    /// which fails what open files still read — then removes the mount's directory and calls `completion`.
    public func close(then completion: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            let released = state.withLock { state in
                state.pulls = [:]
                return Self.takeHolds(of: { _ in true }, from: &state)
            }
            apply { $0.fileSystem.handle(.close) }
            for pull in released { pull.release() }
            let registration = state.withLock { state -> SocketReadiness.Registration? in
                state.stopped = true
                defer { state.registration = nil }
                return state.registration
            }
            Self.unmount(mountpoint)
            // Without the registration the device's end has taken it, and closes the descriptor.
            guard let registration else {
                root.remove()
                return completion()
            }
            registration.cancel { [self] in
                Self.close(descriptor)
                root.remove()
                completion()
            }
        }
    }

    // MARK: The device, on the queue

    private func serve() throws(ByteStreamError) {
        let registration = try SocketReadiness.shared().register(descriptor, queue: queue) { [weak self] _ in
            self?.readable()
        }
        state.withLock { $0.registration = registration }
        registration.arm(.read)
    }

    /// Reads every request waiting, answering each before the next is read, so an INTERRUPT always finds the
    /// request it names already read; then waits again.
    private func readable() {
        var buffer = [UInt8](repeating: 0, count: 8192)
        while !state.withLock({ $0.stopped }) {
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count < 0 {
                switch errno {
                // ENOENT: the request being copied out was aborted (`lock_request`, `fs/fuse/dev.c`); the next read
                // reports the connection's end.
                case EINTR, ENOENT: continue
                case EAGAIN:
                    state.withLock { $0.registration }?.arm(.read)
                    return
                default:
                    return stop("reading the device failed: errno \(errno)")
                }
            }
            guard let incoming = FUSEIncoming(Array(buffer[..<count])) else {
                Self.logger.log(.error, "Read a request of \(count, privacy: .public) bytes that holds no FUSE request")
                continue
            }
            apply { $0.fileSystem.handle(.request(incoming)) }
        }
    }

    /// What carries out one of the filesystem's outputs once the lock is released.
    private enum Effect {
        case write([UInt8])
        /// Pull `item` as attempt `attempt` through its offer's `pull`, held to `version`.
        case pull(FUSEItem, attempt: UInt64, version: FileTime?, Pull?)
        /// Cancel this hold on a pull.
        case cancel(any FUSEPull)
    }

    /// Changes the state by `change`, then carries out what the filesystem asked for, on the device's queue: each reply
    /// written, each pull asked of its item's offer's registration, which the same change saw standing, its hold kept
    /// until the filesystem cancels it or the registration goes, and each cancel.
    private func apply(_ change: (inout State) -> [FUSEFileSystem<POSIXTreeFileSystem>.Output]) {
        let effects = state.withLock { state in
            change(&state).compactMap { output -> Effect? in
                switch output {
                case .reply(let bytes):
                    return .write(bytes)
                case .pull(let item, let attempt, let version):
                    return .pull(item, attempt: attempt, version: version, state.pulls[item.offer])
                case .cancel(let item, let attempt):
                    guard let hold = state.holds[item], hold.attempt == attempt else { return nil }
                    state.holds[item] = nil
                    return .cancel(hold.pull)
                }
            }
        }
        for effect in effects {
            switch effect {
            case .write(let bytes): write(bytes)
            case .cancel(let pull): pull.cancel()
            case .pull(let item, let attempt, let version, let pull):
                let events = events(of: item, attempt: attempt)
                guard let pull else {
                    assertionFailure("a pull of an offer no registration holds")
                    events.ended(nil)
                    continue
                }
                let hold = pull(item.index, version, events)
                let replaced = state.withLock { state in
                    defer { state.holds[item] = (attempt, hold) }
                    return state.holds[item]?.pull
                }
                replaced?.cancel()
            }
        }
    }

    /// What hears attempt `attempt` at pulling `item`, each event handed to the filesystem on the device's queue.
    private func events(of item: FUSEItem, attempt: UInt64) -> FUSEPullEvents {
        FUSEPullEvents(
            arrived: { [self] file, time in
                queue.async { [self] in
                    apply { $0.fileSystem.handle(.arrived(item, attempt: attempt, file: file, modificationTime: time)) }
                }
            },
            advanced: { [self] readable in
                queue.async { [self] in
                    apply { $0.fileSystem.handle(.advanced(item, attempt: attempt, readable: readable)) }
                }
            },
            ended: { [self] path in
                queue.async { [self] in apply { $0.fileSystem.handle(.ended(item, attempt: attempt, path: path)) } }
            })
    }

    private func write(_ bytes: [UInt8]) {
        let written = bytes.withUnsafeBytes { systemWrite(descriptor, $0.baseAddress, $0.count) }
        guard written < 0 else { return }
        switch errno {
        // No request waits under its id: the connection was aborted, or the id was answered already
        // (`fuse_dev_do_write`, `fs/fuse/dev.c`).
        case ENOENT: break
        default:
            assertionFailure("the kernel refused a reply: errno \(errno)")
            Self.logger.log(.error, "The kernel refused a reply: errno \(errno, privacy: .public)")
        }
    }

    /// The device ended without ``close(then:)``: every request held fails, the device closes, and `ended` hears it.
    private func stop(_ reason: String) {
        let registration = state.withLock { state -> SocketReadiness.Registration? in
            guard !state.stopped else { return nil }
            state.stopped = true
            defer { state.registration = nil }
            return state.registration
        }
        guard let registration else { return }
        Self.logger.log(
            .error, "The FUSE filesystem at \(mountpoint, privacy: .public) ended: \(reason, privacy: .public)")
        let released = state.withLock { state in
            state.pulls = [:]
            _ = state.fileSystem.handle(.close)
            return Self.takeHolds(of: { _ in true }, from: &state)
        }
        for pull in released { pull.release() }
        registration.cancel { [self] in
            Self.close(descriptor)
            ended()
        }
    }

    // MARK: Mounting

    /// `fusermount3` mounts `mountpoint` and hands the `/dev/fuse` descriptor back over a socket named in
    /// `_FUSE_COMMFD`, one byte and the descriptor by `SCM_RIGHTS`, as libfuse's `lib/mount.c` asks it to.
    private static func handshake(_ mountpoint: String) throws(FUSEMountFailure) -> Int32 {
        var ends: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, streamSocket, 0, &ends) == 0 else {
            throw FUSEMountFailure(.handshakeFailed, "socketpair: errno \(errno)")
        }
        let (ours, theirs) = (ends[0], ends[1])
        defer { close(ours) }
        let number: Int32 = theirs == 3 ? 4 : 3
        var spawn = ProcessSpawn(["fusermount3", "-o", options, "--", mountpoint])
        spawn.environment = ["_FUSE_COMMFD": String(number)]
        spawn.input = .discarded
        spawn.output = .discarded
        spawn.error = .captured
        spawn.passing = [(theirs, number)]
        let child: SpawnedProcess
        do throws(SpawnFailure) {
            child = try spawn.start()
        } catch {
            close(theirs)
            throw error.number == ENOENT
                ? FUSEMountFailure(.helperMissing, "fusermount3 is not on PATH")
                : FUSEMountFailure(.handshakeFailed, "fusermount3 did not start: errno \(error.number)")
        }
        close(theirs)
        // The helper exits once it has sent the descriptor, so its standard error ends before the socket is read,
        // and neither side waits on the other.
        let said = message(child.readCaptured(limit: 4096))
        let termination = child.wait()
        var received: Int32 = -1
        _ = kernova_receive_descriptor(ours, &received)
        guard received >= 0 else {
            throw FUSEMountFailure(
                .refused,
                "fusermount3 \(describe(termination)) with no descriptor: \(said.isEmpty ? "(no message)" : said)")
        }
        return received
    }

    /// Reads the kernel's `FUSE_INIT` and answers it; the mount stands once it is answered.
    private static func initialize(_ descriptor: Int32) throws(FUSEMountFailure) -> FUSEInitReply {
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        var buffer = [UInt8](repeating: 0, count: 8192)
        var count = -1
        while count < 0 {
            count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            guard count < 0 else { break }
            guard errno == EAGAIN || errno == EINTR else {
                throw FUSEMountFailure(.handshakeFailed, "reading FUSE_INIT failed: errno \(errno)")
            }
            var wait = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&wait, 1, initDeadlineMilliseconds) > 0 else {
                throw FUSEMountFailure(.handshakeFailed, "the kernel sent no FUSE_INIT")
            }
        }
        guard let incoming = FUSEIncoming(Array(buffer[..<count])), case .initialize(let request) = incoming.request
        else {
            throw FUSEMountFailure(.handshakeFailed, "the device's first request is not FUSE_INIT")
        }
        let pending = FUSEPending<FUSEAnswer.Initialized>(incoming.header.unique)
        switch FUSEInitNegotiation.reply(to: request) {
        case .success(let reply):
            guard send(pending.reply(reply), to: descriptor) else {
                throw FUSEMountFailure(.handshakeFailed, "the kernel refused the FUSE_INIT reply: errno \(errno)")
            }
            return reply
        case .failure(let kernel):
            _ = send(pending.error(.protocolError), to: descriptor)
            throw FUSEMountFailure(.handshakeFailed, "the kernel speaks FUSE \(kernel.major).\(kernel.minor)")
        }
    }

    private static func send(_ bytes: [UInt8], to descriptor: Int32) -> Bool {
        bytes.withUnsafeBytes { systemWrite(descriptor, $0.baseAddress, $0.count) } == bytes.count
    }

    /// `fusermount3 -u -z`: the path is unmounted at once, the filesystem staying for what has it open.
    static func unmount(_ mountpoint: String) {
        var spawn = ProcessSpawn(["fusermount3", "-u", "-z", "--", mountpoint])
        spawn.input = .discarded
        spawn.output = .discarded
        spawn.error = .captured
        guard let child = try? spawn.start() else {
            return logger.log(.error, "Cannot run fusermount3 to unmount \(mountpoint, privacy: .public)")
        }
        let said = message(child.readCaptured(limit: 4096))
        let termination = child.wait()
        guard termination != .exited(0) else { return }
        logger.log(
            .error,
            "fusermount3 \(describe(termination), privacy: .public) unmounting \(mountpoint, privacy: .public): \(said, privacy: .public)"
        )
    }

    /// What a helper wrote to standard error, without the line breaks and spaces around it.
    private static func message(_ bytes: [UInt8]) -> String {
        let blank: Set<UInt8> = [0x09, 0x0A, 0x0D, 0x20]
        guard let first = bytes.firstIndex(where: { !blank.contains($0) }),
            let last = bytes.lastIndex(where: { !blank.contains($0) })
        else { return "" }
        return String(decoding: bytes[first...last], as: UTF8.self)
    }

    private static func describe(_ termination: SpawnedProcess.Termination?) -> String {
        switch termination {
        case .exited(let status): "exited \(status)"
        case .signaled(let signal): "was ended by signal \(signal)"
        case nil: "ended"
        }
    }

    private static func close(_ descriptor: Int32) {
        _ = systemClose(descriptor)
    }

    private static func now() -> FileTime {
        var time = timespec()
        clock_gettime(CLOCK_REALTIME, &time)
        return FileTime(seconds: Int64(time.tv_sec), nanoseconds: Int64(time.tv_nsec))
    }

    /// Unmounts the mount an exited process's root holds before the root goes, which a dead mount would stop.
    private struct MountRetirement: AbandonedStagingRetirement {
        func retireAbandoned(_ roots: [URL], then remove: @escaping @Sendable () -> Void) {
            DispatchQueue.global().async { Self.unmount(roots, then: remove) }
        }

        private static func unmount(_ roots: [URL], then remove: @Sendable () -> Void) {
            for root in roots {
                let mount = root.appendingPathComponent("mount", isDirectory: true).path
                var rootStatus = stat()
                var mountStatus = stat()
                let mounted =
                    lstat(mount, &mountStatus) != 0
                    ? errno == ENOTCONN
                    : lstat(root.path, &rootStatus) == 0 && rootStatus.st_dev != mountStatus.st_dev
                if mounted { FUSEMount.unmount(mount) }
            }
            remove()
        }
    }
}

/// What hears a pull of a published item, from any thread: a file handed over as it lands, with the modification time
/// its entry declares; every byte below a count landed; and the pull's end, once — the absolute path it landed at, or
/// nil when it failed.
public struct FUSEPullEvents: Sendable {
    public let arrived: @Sendable (any FUSEArrivingFile, FileTime) -> Void
    public let advanced: @Sendable (UInt64) -> Void
    public let ended: @Sendable ([UInt8]?) -> Void
}

/// The filesystem's hold on a pull of a published item.
public protocol FUSEPull: Sendable {
    /// Lets go of it because nothing reads it any more: a pull still running is cancelled, and what it landed goes.
    func cancel()
    /// Lets go of it because its offer went: what it landed goes, a pull still running ending with the offer.
    func release()
}

/// Why a filesystem was not mounted.
public struct FUSEMountFailure: Error, Sendable {
    /// What failed.
    public enum Cause: Sendable {
        /// `fusermount3` is not installed where `PATH` finds it.
        case helperMissing
        /// `fusermount3` ran and handed back no mount: it, or a policy, refused it.
        case refused
        /// The mount's directory could not be made.
        case mountpointUnavailable
        /// The handshake or the kernel's `FUSE_INIT` failed.
        case handshakeFailed
    }

    public let cause: Cause
    /// What failed, as the step that failed saw it.
    public let detail: String

    init(_ cause: Cause, _ detail: String) {
        self.cause = cause
        self.detail = detail
    }
}
#endif
