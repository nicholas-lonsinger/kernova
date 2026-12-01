import Foundation
import Synchronization
import Testing
import Virtualization

@testable import KernovaVirtualization

/// Scripted stand-in for `NetworkAttachmentInstalling`, so handle tests drive
/// the queue-side install outcome without the live VM a `VMSession` needs.
final class MockNetworkAttachmentInstall: NetworkAttachmentInstalling {
    /// Each apply's build, in call order; `nil` once it has run.
    private let builds = Mutex<[(@Sendable () -> VZNetworkDeviceAttachment?)?]>([])

    func applyNetworkAttachment(_ make: @escaping @Sendable () -> VZNetworkDeviceAttachment?) {
        builds.withLock { $0.append(make) }
    }

    func detachNetworkAttachment() {}

    /// Runs the build of the apply at `index` once, as the session's queue
    /// does, then drops that build. `nil` when it found nothing.
    func runBuild(ofApplyAt index: Int) -> VZNetworkDeviceAttachment? {
        let make = builds.withLock { builds in
            defer { builds[index] = nil }
            return builds[index]
        }
        guard let make else {
            Issue.record("The build of apply \(index) already ran")
            return nil
        }
        return make()
    }
}
