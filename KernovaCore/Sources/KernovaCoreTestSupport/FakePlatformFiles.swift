import Foundation

@testable import KernovaCore

/// A `VMPlatformFileWriting` that writes stand-ins where Virtualization would
/// write the firmware and platform files: the files exist, under the names the
/// bundle reads them by, and hold nothing Virtualization could open.
package struct FakePlatformFiles: VMPlatformFileWriting {
    package init() {}

    package func ensureEFIVariableStore(bundleURL: URL) throws {
        let url = VMBundleLayout(bundleURL: bundleURL).efiVariableStoreURL
        guard !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return }
        try Data().write(to: url)
    }

    /// Writes an empty auxiliary storage over any there.
    package func createMacAuxiliaryStorage(bundleURL: URL, hardwareModel: Data) throws {
        try Data().write(to: VMBundleLayout(bundleURL: bundleURL).auxiliaryStorageURL)
    }
}
