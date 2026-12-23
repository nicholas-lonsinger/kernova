import Foundation
import KernovaCommandModel

extension VMGuestOS {
    package var iconName: String {
        switch self {
        case .macOS: "apple.logo"
        case .linux: "terminal.fill"
        }
    }

    /// The CPU count a new guest of this OS gets on a host bounded by `limits`.
    func defaultCPUCount(within limits: VMResourceLimits) -> Int {
        let preferred: Int
        switch self {
        case .macOS: preferred = 4
        case .linux: preferred = 2
        }
        return limits.cpuCount.clamp(preferred)
    }

    /// The memory a new guest of this OS gets on a host bounded by `limits`.
    func defaultMemorySize(within limits: VMResourceLimits) -> VMMemorySize {
        let preferred: VMMemorySize
        switch self {
        case .macOS: preferred = .gibibytes(8)
        case .linux: preferred = .gibibytes(4)
        }
        return limits.memorySize.clamp(preferred)
    }

    /// Default size used when creating a new disk image; one of `allDiskSizes`.
    package static let defaultDiskSizeInGB = 100

    /// Every disk size offered, in GB, matching the bundled ASIF templates.
    package static let allDiskSizes = [
        10, 15, 20, 25, 50, 75, 100, 150, 200, 250,
        500, 750, 1000, 1500, 2000, 2500, 5000, 7500, 10000,
    ]

    /// Whether every shared directory rides one directory-sharing device — a
    /// macOS guest's automount device — rather than a device each, so the
    /// shares can change while at least one remains without changing the
    /// machine's devices.
    package var sharesDirectoriesThroughOneDevice: Bool {
        switch self {
        case .macOS: true
        case .linux: false
        }
    }
}
