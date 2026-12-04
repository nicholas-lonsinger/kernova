import Foundation
import KernovaCommandModel

/// How a failure Virtualization reported is classified: which is the running-VM
/// cap, which are file-lock contention a start retries, and what a log line
/// says about the chain beneath one.
package enum VirtualizationFailure {
    /// `VZErrorDomain` and the `VZErrorCode`s classified here, as
    /// `Virtualization/VZError.h` declares them.
    enum Framework {
        static let errorDomain = "VZErrorDomain"

        enum Code: Int {
            case invalidVirtualMachineConfiguration = 2
            case virtualMachineLimitExceeded = 6
            case efiVariableInaccessible = 50002
        }
    }

    /// How VZ reported that another process holds the lock on one of a VM's
    /// backing files.
    package enum FileLockContention: Sendable {
        /// VZ named the lock itself: "Failed to lock auxiliary storage", or the
        /// disk-image equivalent, carrying a POSIX `EAGAIN`.
        case lockRefused
        /// VZ could not access the EFI variable store, which is how it reports
        /// a held lock on the store — though `VZError.h` says of the code only
        /// that the framework can't access the store.
        case efiVariableStoreInaccessible
    }

    /// Classifies VZ's refusal of a start as its advisory file-lock contention
    /// on one of the VM's backing files, `nil` for any other failure.
    ///
    /// Both reports are `.invalidVirtualMachineConfiguration`, told from a
    /// genuinely invalid configuration by what lies beneath — matching
    /// localized text would be locale-fragile. An EFI guest's variable store is
    /// the first file VZ locks, so its refusal is always the second shape,
    /// worded "The boot loader is invalid"; a store VZ cannot open carries the
    /// open's POSIX error instead
    /// (docs/research/2026-12-03-vz-efi-variable-store-lock.md). A disk-image
    /// attach failure arrives wrapped in a `ConfigurationBuilderError`, so
    /// unwrap before matching or the contention retry never fires.
    package nonisolated static func fileLockContention(_ error: Error) -> FileLockContention? {
        if let builderError = error as? ConfigurationBuilderError,
            let underlying = builderError.underlyingAttachError
        {
            return fileLockContention(underlying)
        }
        let chain = underlyingErrorChain(error as NSError)
        guard let refusal = chain.first, refusal.domain == Framework.errorDomain,
            Framework.Code(rawValue: refusal.code) == .invalidVirtualMachineConfiguration,
            chain.count > 1
        else { return nil }
        if chain[1].domain == NSPOSIXErrorDomain, chain[1].code == Int(EAGAIN) { return .lockRefused }
        let storeInaccessible = chain.dropFirst().contains {
            $0.domain == Framework.errorDomain && Framework.Code(rawValue: $0.code) == .efiVariableInaccessible
        }
        return storeInaccessible ? .efiVariableStoreInaccessible : nil
    }

    /// How far an `NSUnderlyingErrorKey` walk follows the chain — framework
    /// `userInfo` can nest arbitrarily deep, or cyclically.
    nonisolated private static let maxUnderlyingErrorDepth = 4

    /// Returns `true` when `error`, or anything within
    /// ``maxUnderlyingErrorDepth`` of its `NSUnderlyingErrorKey` chain, is
    /// `VZError.Code.virtualMachineLimitExceeded`.
    ///
    /// `VZMacOSInstaller.install()` surfaces the cap as `.installationFailed`
    /// carrying the real code underneath, so the top level alone identifies it
    /// on the plain-start path only.
    nonisolated static func isVirtualMachineLimitExceeded(_ error: Error) -> Bool {
        underlyingErrorChain(error as NSError).contains {
            $0.domain == Framework.errorDomain
                && Framework.Code(rawValue: $0.code) == .virtualMachineLimitExceeded
        }
    }

    /// `domain code` for each error *under* `error`, bounded by
    /// ``maxUnderlyingErrorDepth``; `"none"` when nothing is nested.
    package static func underlyingChainDescription(_ error: NSError) -> String {
        let nested = underlyingErrorChain(error).dropFirst()
        guard !nested.isEmpty else { return "none" }
        return nested.map { "\($0.domain) \($0.code)" }.joined(separator: " → ")
    }

    /// `error` followed by up to ``maxUnderlyingErrorDepth`` of its
    /// `NSUnderlyingErrorKey` ancestors.
    nonisolated private static func underlyingErrorChain(_ error: NSError) -> [NSError] {
        var chain: [NSError] = []
        var current: NSError? = error
        while let nsError = current, chain.count <= maxUnderlyingErrorDepth {
            chain.append(nsError)
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return chain
    }

    /// `true` when `error` is a failed save-file restore.
    package static func isRestoreFailure(_ error: Error) -> Bool {
        guard let virtualizationError = error as? VirtualizationError,
            case .restoreFailed = virtualizationError
        else { return false }
        return true
    }

    /// `error` with one `restoreFailed` wrapper peeled off, so the contention
    /// and transience classifiers can read the VZ failure underneath.
    package static func unwrappedRestoreFailure(_ error: Error) -> Error {
        guard let virtualizationError = error as? VirtualizationError,
            case .restoreFailed(let underlying, _) = virtualizationError
        else { return error }
        return underlying
    }
}

// MARK: - Errors

package enum VirtualizationError: LocalizedError {
    case noVirtualMachine
    case noSaveFile
    /// The file system turned the removal of the suspend slot down, so the VM
    /// is still resting on the session the discard was asked to end.
    case savedStateNotDiscarded
    /// `hostLocked` is whether this Mac's protected data was unavailable when
    /// the restore failed: the VM helper's Secure Enclave key is when-unlocked
    /// class (`docs/research/2026-09-30-vz-restore-matches-machine-shape-and-device-set.md`),
    /// so no restore succeeds until the Mac is unlocked.
    case restoreFailed(underlying: any Error, hostLocked: Bool = false)
    /// The revert wrote the snapshot back, and bringing the VM up on it failed.
    case revertResumeFailed(underlying: any Error)
    /// A start kept meeting VZ's lock on one of the VM's files
    /// (``VirtualizationFailure/fileLockContention(_:)``) until its retries
    /// ran out. `label` names the attachment, `nil` for the VM's own files.
    case fileLockHeld(label: String?, underlying: any Error)

    package var errorDescription: String? {
        switch self {
        case .noVirtualMachine:
            "No virtual machine instance is available."
        case .noSaveFile:
            "No saved state file found."
        case .savedStateNotDiscarded:
            // The VM still holds the session, so it is still offered — nothing
            // was lost, and the same command is the way to try again.
            "The saved state could not be deleted."
        case .restoreFailed(let underlying, let hostLocked):
            // States what is known and stops. Nothing here can tell whether a
            // second attempt would fare better — after the device set has
            // diverged from the one the state was written with, none ever will
            // — and which commands the VM offers is its own state's answer.
            "Could not restore the saved state: \(underlying.localizedDescription)\n\n"
                + (hostLocked
                    ? "This Mac is locked, and a saved state can be restored only while it is unlocked. "
                    : "")
                + "The saved state was kept."
        case .revertResumeFailed(let underlying):
            "The virtual machine was reverted to the snapshot, but it could not be "
                + "resumed: \(underlying.localizedDescription)\n\n"
                + "The reverted state was kept — choose Resume to try again."
        case .fileLockHeld(let label, _):
            label.map {
                "Couldn\u{2019}t open \u{201C}\($0)\u{201D} because another process is using it. "
                    + "If a virtual machine that uses it was just stopped, try again in a moment."
            }
                ?? ("Couldn\u{2019}t open the virtual machine\u{2019}s files because another process is using them. "
                    + "If a virtual machine that uses them was just stopped, try again in a moment.")
        }
    }
}

/// Bridges a wrapped underlying error into `NSUnderlyingErrorKey` so the
/// chain-walking classifiers (`isVirtualMachineLimitExceeded`,
/// `underlyingChainDescription`) see through the wrapper.
extension VirtualizationError: CustomNSError {
    package var errorUserInfo: [String: Any] {
        switch self {
        case .restoreFailed(let underlying, _), .revertResumeFailed(let underlying),
            .fileLockHeld(_, let underlying):
            [NSUnderlyingErrorKey: underlying as NSError]
        default:
            [:]
        }
    }
}
