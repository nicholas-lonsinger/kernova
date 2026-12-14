import DequeModule

/// Work sent from any thread, run on the main actor in the order it was sent, each piece as a main-actor job of its
/// own — never inline: work sent from the main actor runs after its sender returns.
///
/// Each send queues its job under the lock that orders the work, so the jobs are queued in the order the work is,
/// each at the point its send was made; and each job runs the oldest work not yet run, so the work runs in the order
/// sent whichever job runs first.
///
/// It asserts no isolation, so the order holds in a process serving its main queue with `dispatchMain()`, where
/// `MainActor.assumeIsolated` in a main-queue block traps under the runtime's legacy executor check.
public final class MainActorInbox: Sendable {
    private let pending = Locked<Deque<@MainActor @Sendable () -> Void>>([])

    /// An empty inbox.
    public init() {}

    /// Queues `work` behind everything sent before it.
    public func send(_ work: @escaping @MainActor @Sendable () -> Void) {
        pending.withLock { pending in
            pending.append(work)
            Task { @MainActor in self.runOldest() }
        }
    }

    /// Runs the oldest work not yet run, of which there is some: each send queued its job after its work.
    @MainActor
    private func runOldest() {
        let work = pending.withLock { $0.removeFirst() }
        work()
    }
}
