import Foundation
import KernovaCommandModel
import Synchronization

#if SWIFT_PACKAGE
import KernovaTestSupport
#endif

@testable import KernovaCore

/// A coordinated write another process holds on a bundle — as Universal
/// Control held one on a drop it never finished — taken on a thread of its
/// own and held until ``release()``.
final class HeldWriteClaim: Sendable {
    private let held = Mutex(false)
    private let changed = AsyncGate()
    private let released = DispatchSemaphore(value: 0)

    var isHeld: Bool { held.withLock { $0 } }

    /// The claim on the bundle at `url`, once coordination has granted it.
    static func taken(on url: URL) async throws -> HeldWriteClaim {
        let claim = HeldWriteClaim()
        let waits = OffTaskWaits()
        Thread.detachNewThread {
            var error: NSError?
            NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: [], error: &error) { _ in
                claim.held.withLock { $0 = true }
                claim.changed.notify()
                waits.run { try Backstop("the test's release of the write claim").wait(for: claim.released) }
                claim.held.withLock { $0 = false }
            }
        }
        try await claim.changed.wait(named: "the write claim's grant") { claim.isHeld }
        return claim
    }

    func release() {
        released.signal()
    }
}

/// A `<name>.kernova` bundle on disk in `directory`, holding `configuration`
/// — a fresh Linux one called `name` by default — read through file
/// coordination as any bundle another process puts there is.
@discardableResult
func makeDiskBundle(
    named name: String, in directory: URL, configuration: VMConfiguration? = nil
) throws -> (url: URL, id: UUID) {
    let config =
        configuration
        ?? VMConfiguration(
            name: name, guestOS: .linux, bootMode: .efi, cpuCount: VMGuestOS.linux.hostCPUCount,
            memorySizeInGB: VMGuestOS.linux.hostMemorySize)
    let url = directory.appendingPathComponent("\(name).kernova", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    try VMStagedBundle.fixtureForTesting(at: url, access: CoordinatedBundleFileAccess()).writeInitial(config)
    return (url, config.id)
}
