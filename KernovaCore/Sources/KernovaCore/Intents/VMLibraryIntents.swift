import AppIntents
import Foundation
import KernovaCommandModel

/// Copies a bundle a workflow holds into the library.
struct ImportVMIntent: AppIntent {
    static let title: LocalizedStringResource = "Import Virtual Machine"
    static let description: IntentDescription? = IntentDescription(
        "Copies a virtual machine bundle into the library and returns the imported virtual machine once the copy is complete.",
        categoryName: "Virtual Machines",
        resultValueName: "Virtual Machine")

    /// The bundle to copy. What a workflow may hand it is
    /// ``VMBundleFile/supportedContentTypes``, which is the whole of what an
    /// import accepts — there is nothing narrower for this parameter to say.
    @Parameter(title: "Virtual Machine Bundle")
    var file: VMBundleFile

    @Dependency private var gateway: VMIntentGateway

    static var parameterSummary: some ParameterSummary {
        Summary("Import \(\.$file)")
    }

    /// A file the framework can name but not locate is the one failure worded
    /// here: the read that would say why answered `nil` rather than throwing,
    /// so there is no system reason to pass on.
    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<VMEntity> {
        guard let url = try await file.id.fileURL else {
            throw CommandError.operationFailed(
                verb: .importVM,
                message:
                    "The chosen virtual machine bundle could not be opened. Choose it again in "
                    + "this shortcut, then run it.")
        }
        return .result(value: try await gateway.importVM(from: url))
    }
}

struct CloneVMIntent: AppIntent {
    static let title: LocalizedStringResource = "Clone Virtual Machine"
    static let description: IntentDescription? = IntentDescription(
        "Copies a virtual machine's bundle into a new one. With Wait for Copy on, returns the new virtual machine once the copy is complete, and fails if the copy fails or is cancelled; with it off, returns the new virtual machine while its copy is still being written.",
        categoryName: "Virtual Machines",
        resultValueName: "Virtual Machine")

    @Parameter(title: "Virtual Machine")
    var vm: VMEntity

    @Parameter(title: "As", default: .followPreference)
    var outcome: VMCloneOutcome

    @Parameter(title: "Wait for Copy", default: true)
    var waitsForCopy: Bool

    @Dependency private var gateway: VMIntentGateway

    static var parameterSummary: some ParameterSummary {
        Summary("Clone \(\.$vm)") {
            \.$outcome
            \.$waitsForCopy
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<VMEntity> {
        .result(
            value: try await gateway.clone(
                vm.id, outcome: outcome.outcome, waitForOutcome: waitsForCopy))
    }
}

struct RenameVMIntent: AppIntent {
    static let title: LocalizedStringResource = "Rename Virtual Machine"
    static let description: IntentDescription? = IntentDescription(
        "Gives a virtual machine a new display name.", categoryName: "Virtual Machines")

    @Parameter(title: "Virtual Machine")
    var vm: VMEntity

    @Parameter(title: "Name")
    var name: String

    @Dependency private var gateway: VMIntentGateway

    static var parameterSummary: some ParameterSummary {
        Summary("Rename \(\.$vm) to \(\.$name)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await gateway.rename(vm.id, to: name)
        return .result()
    }
}

/// Moves a VM's bundle to the Trash, or deletes it immediately.
///
/// No external files, because a Shortcut never showed the user which files
/// those are.
struct DeleteVMIntent: ConsentingIntent {
    static let title: LocalizedStringResource = "Delete Virtual Machine"
    static let description: IntentDescription? = IntentDescription(
        "Moves a virtual machine's bundle to the Trash, or with Delete Immediately on, deletes it without the Trash, which can't be undone. Files stored outside the bundle are left alone.",
        categoryName: "Virtual Machines")

    @Parameter(title: "Virtual Machine")
    var vm: VMEntity

    @Parameter(title: "Delete Immediately", default: false)
    var deletesImmediately: Bool

    @Parameter(title: "Confirm Before Deleting", default: true)
    var confirmsFirst: Bool

    @Dependency private var gateway: VMIntentGateway

    static var parameterSummary: some ParameterSummary {
        Summary("Delete \(\.$vm)") {
            \.$deletesImmediately
            \.$confirmsFirst
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await runWithConsent { consent in
            try await gateway.delete(vm.id, permanently: deletesImmediately, consent: consent)
        }
        return .result()
    }
}

struct CancelPreparingIntent: ConsentingIntent {
    static let title: LocalizedStringResource = "Cancel Virtual Machine Copy"
    static let description: IntentDescription? = IntentDescription(
        "Stops a create, clone, or import that is still writing, removing what it has written. Finishes once the cancel is taken, before the removal.",
        categoryName: "Virtual Machines")

    @Parameter(title: "Virtual Machine")
    var vm: VMEntity

    @Parameter(title: "Confirm Before Cancelling", default: true)
    var confirmsFirst: Bool

    @Dependency private var gateway: VMIntentGateway

    static var parameterSummary: some ParameterSummary {
        Summary("Cancel the copy of \(\.$vm)") {
            \.$confirmsFirst
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await runWithConsent { consent in
            try await gateway.cancelPreparing(vm.id, consent: consent)
        }
        return .result()
    }
}

struct CancelGuestSetupIntent: ConsentingIntent {
    static let title: LocalizedStringResource = "Cancel Guest Setup"
    static let description: IntentDescription? = IntentDescription(
        "Interrupts the install, download, or verification a virtual machine's first start is running. Finishes once the cancel is taken, while the setup may still be ending; the virtual machine and its bundle are kept, and its next start begins its guest setup again.",
        categoryName: "Virtual Machines")

    @Parameter(title: "Virtual Machine")
    var vm: VMEntity

    @Parameter(title: "Confirm Before Cancelling", default: true)
    var confirmsFirst: Bool

    @Dependency private var gateway: VMIntentGateway

    static var parameterSummary: some ParameterSummary {
        Summary("Cancel the guest setup of \(\.$vm)") {
            \.$confirmsFirst
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await runWithConsent { consent in
            try await gateway.cancelGuestSetup(vm.id, consent: consent)
        }
        return .result()
    }
}
