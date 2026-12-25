import KernovaCommandModel
import KernovaTestSupport
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport
@testable import KernovaUI

/// The confirmation outcomes of the write path every setting that can ask for
/// consent goes through, on every surface offering it.
@Suite("ConsentedSettingWrite", .caseScoped)
@MainActor
struct ConsentedSettingWriteTests {
    private let preferences = makeTestPreferences()

    private func makeSetting(
        _ hostState: VMHostState
    ) -> (setting: ConsentedSettingWrite, instance: VMInstance, refreshes: () -> Int) {
        let viewModel = makeSettingsViewModel(preferences: preferences)
        let instance = viewModel.library.registerFixture(
            name: "Clipboard VM", guestOS: .macOS, hostState: hostState)
        var refreshes = 0
        let setting = ConsentedSettingWrite(
            instance: instance, viewModel: viewModel, refresh: { refreshes += 1 })
        return (setting, instance, { refreshes })
    }

    @Test("Confirming sharing over a passthrough flag already set starts passthrough")
    func confirmSharingOverAStalePassthroughFlag() {
        let (setting, instance, _) = makeSetting(VMHostState(clipboardPassthroughEnabled: true))
        #expect(!instance.hostState.clipboardPassthroughIsEffective)

        setting.write(
            VMConfigurationKeyRegistry.clipboardSharing.assigning(true), confirmingIn: nil,
            consent: Consent([.enableClipboardPassthrough]))

        #expect(instance.hostState.clipboardSharingEnabled)
        #expect(instance.hostState.clipboardPassthroughIsEffective)
    }

    @Test("A write asking for consent with no window to ask in writes nothing and re-renders every surface")
    func unconfirmableWriteWritesNothingAndRefreshes() {
        let (setting, instance, refreshes) = makeSetting(VMHostState(clipboardSharingEnabled: true))

        setting.write(
            VMConfigurationKeyRegistry.clipboardPassthrough.assigning(true), confirmingIn: nil)

        #expect(!instance.hostState.clipboardPassthroughEnabled)
        #expect(refreshes() == 1)
    }
}
