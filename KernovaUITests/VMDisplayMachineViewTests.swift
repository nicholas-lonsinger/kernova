import AppKit
import Testing

@testable import KernovaUI

/// When the VM's screen asks the framework to take system hot keys.
@Suite("VM Display Machine View Tests", .serialized, .scopedWindows)
@MainActor
struct VMDisplayMachineViewTests {
    /// One thing that can happen to the display or to the keyboard beside it.
    enum Step: CaseIterable {
        case settingOn, settingOff, focusDisplay, focusElsewhere, leaveWindow, enterWindow
    }

    private final class OtherResponder: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    @Test("System keys are captured only while the setting is on and the display holds the keyboard")
    func capturesSystemKeysOnlyWhileFocused() {
        let steps = Step.allCases
        var sequences: [[Step]] = [[]]
        for _ in 0..<4 {
            sequences = sequences.flatMap { sequence in steps.map { sequence + [$0] } }
        }
        for sequence in sequences {
            let window = makeTestWindow(styleMask: [.titled])
            let content = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
            let display = VMDisplayMachineView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
            let other = OtherResponder(frame: NSRect(x: 100, y: 0, width: 100, height: 100))
            window.contentView = content
            content.addSubview(display)
            content.addSubview(other)
            window.makeFirstResponder(other)

            var settingOn = false
            var displayFocused = false
            for step in sequence {
                switch step {
                case .settingOn:
                    display.sendsSystemKeysWhileFocused = true
                    settingOn = true
                case .settingOff:
                    display.sendsSystemKeysWhileFocused = false
                    settingOn = false
                case .focusDisplay:
                    guard display.window != nil else { continue }
                    window.makeFirstResponder(display)
                    displayFocused = true
                case .focusElsewhere:
                    window.makeFirstResponder(other)
                    displayFocused = false
                case .leaveWindow:
                    display.removeFromSuperview()
                    displayFocused = false
                case .enterWindow:
                    guard display.window == nil else { continue }
                    content.addSubview(display)
                }
                #expect(
                    display.capturesSystemKeys == (settingOn && displayFocused),
                    "after \(sequence) at \(step)")
            }
            window.close()
        }
    }
}
