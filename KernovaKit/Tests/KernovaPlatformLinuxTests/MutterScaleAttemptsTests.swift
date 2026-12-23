#if os(Linux)
import KernovaPlatformLinux
import Testing

@Suite("Asking Mutter for a scale")
struct MutterScaleAttemptsTests {
    /// What a Mutter does with each apply. Nothing documents when its serial changes, so every way of not taking the
    /// scale comes with the serial kept and with it moved.
    enum Behavior: CaseIterable {
        case takes, resizesUnderTheFirstAsk
        case keeps, keepsWithANewSerial
        case landsElsewhere, alternates
    }

    private struct ModelMutter {
        let behavior: Behavior
        var state = MutterDisplayState(
            serial: 1,
            layout: .init(logicalMonitors: [
                .init(
                    x: 0, y: 0, scale: 1, transform: 0, isPrimary: true,
                    monitors: [.init(connector: "Virtual-1", modeID: "1920x1200@60")])
            ]))
        var applies = 0

        mutating func apply(_ scale: UInt32) {
            applies += 1
            switch behavior {
            case .takes: setScale(Double(scale))
            case .resizesUnderTheFirstAsk where applies == 1:
                state.serial += 1
                state.layout.logicalMonitors[0].monitors[0].modeID = "2560x1600@60"
            case .resizesUnderTheFirstAsk: setScale(Double(scale))
            case .keeps: break
            case .keepsWithANewSerial: state.serial += 1
            case .landsElsewhere: setScale(1.25)
            case .alternates: setScale(applies.isMultiple(of: 2) ? 1 : 1.25)
            }
        }

        mutating func setScale(_ scale: Double) { state.layout.logicalMonitors[0].scale = scale }
    }

    /// Asks as the agent does on each change it reads, giving up well past any bound.
    private func settle(_ attempts: inout MutterScaleAttempts, _ mutter: inout ModelMutter) {
        for _ in 0..<20 where attempts.shouldApply(to: mutter.state.layout) { mutter.apply(2) }
    }

    @Test(
        "The asking ends whatever Mutter does, and a scale set over the asked one is asked back",
        arguments: Behavior.allCases)
    func ends(_ behavior: Behavior) {
        var attempts = MutterScaleAttempts(scale: 2)
        var mutter = ModelMutter(behavior: behavior)
        settle(&attempts, &mutter)
        // No behavior shows more than two layouts short of the scale.
        #expect(mutter.applies <= 2)

        let reaches = behavior == .takes || behavior == .resizesUnderTheFirstAsk
        #expect(mutter.state.layout.isScaled(by: 2) == reaches)

        guard reaches else { return }
        mutter.setScale(1)
        settle(&attempts, &mutter)
        #expect(mutter.state.layout.isScaled(by: 2))
    }
}
#endif
