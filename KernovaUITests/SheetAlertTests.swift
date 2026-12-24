import AppKit
import Testing

@testable import KernovaCore
@testable import KernovaUI

/// `presentSheetAlert(_:in:didDismiss:unanswered:completion:)` can't be unit-tested directly.
///
/// `NSAlert.beginSheetModal(for:)` requires a real window + run loop. The
/// two pure helpers it delegates to (`configureNSAlertButton` and
/// `dispatchAction(for:buttons:unanswered:)`) are testable in isolation and carry
/// the logic worth verifying.
@Suite("SheetAlert Tests", .caseScoped)
@MainActor
struct SheetAlertTests {
    // MARK: - configureNSAlertButton

    @Test(".destructive role clears the key equivalent and sets destructive tint")
    func destructiveRoleTints() {
        let button = NSButton()
        configureNSAlertButton(button, role: .destructive)
        #expect(button.keyEquivalent.isEmpty)
        #expect(button.hasDestructiveAction)
    }

    // MARK: - dispatchAction

    @Test("a response naming no button runs Cancel's action and no other")
    func unansweredAlertRunsCancel() {
        var fired: [String] = []
        let buttons = [
            AlertButton("Go", role: .default, action: { fired.append("go") }),
            AlertButton("Stop", role: .cancel, action: { fired.append("stop") }),
            AlertButton("Erase", role: .destructive, action: { fired.append("erase") }),
        ]

        // What AppKit ends an alert sheet with as a quit goes through.
        dispatchAction(for: .abort, buttons: buttons)

        #expect(fired == ["stop"])
    }
}
