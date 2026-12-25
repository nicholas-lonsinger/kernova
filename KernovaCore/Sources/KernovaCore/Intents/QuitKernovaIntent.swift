import AppIntents
import Foundation

/// Quits Kernova from a Shortcut — the explicit quit that ends a process a
/// Shortcut or the `kernova` tool brought up.
struct QuitKernovaIntent: AppIntent {
    static let title: LocalizedStringResource = "Quit Kernova"
    static let description: IntentDescription? = IntentDescription(
        "Asks Kernova to quit, which saves the session of every running or paused virtual machine on its way out. Finishes once Kernova has taken the request, before any of that is done. If one can’t be saved, Kernova stays open and shows why.",
        categoryName: "Virtual Machines")

    @Dependency private var gateway: VMIntentGateway

    static var parameterSummary: some ParameterSummary {
        Summary("Quit Kernova")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await gateway.quit()
        return .result()
    }
}
