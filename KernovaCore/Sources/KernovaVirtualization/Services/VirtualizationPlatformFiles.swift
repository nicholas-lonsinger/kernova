import Foundation
import KernovaCore
import KernovaLogging
import Virtualization

/// The firmware and platform files of a VM bundle, as Virtualization writes
/// them.
package struct VirtualizationPlatformFiles: VMPlatformFileWriting {
    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "VMBundleMachineFiles")

    package init() {}

    package func ensureEFIVariableStore(bundleURL: URL) throws {
        let url = VMBundleLayout(bundleURL: bundleURL).efiVariableStoreURL
        guard !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return }
        _ = try VZEFIVariableStore(creatingVariableStoreAt: url, options: [])
        Self.logger.log(
            .notice,
            "Created the EFI variable store in '\(bundleURL.lastPathComponent, privacy: .public)'")
    }

    package func createMacAuxiliaryStorage(bundleURL: URL, hardwareModel: Data) throws {
        guard let model = VZMacHardwareModel(dataRepresentation: hardwareModel) else {
            throw ConfigurationBuilderError.invalidHardwareModel
        }
        // Without `.allowOverwrite`, a second Start after an install that got past
        // setup but didn't finish throws "File exists" before the installer runs.
        _ = try VZMacAuxiliaryStorage(
            creatingStorageAt: VMBundleLayout(bundleURL: bundleURL).auxiliaryStorageURL, hardwareModel: model,
            options: [.allowOverwrite])
        Self.logger.log(
            .info,
            "Created the auxiliary storage in '\(bundleURL.lastPathComponent, privacy: .public)'")
    }
}
