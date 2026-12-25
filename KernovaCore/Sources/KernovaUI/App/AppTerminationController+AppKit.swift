import Cocoa
import KernovaAppRegistry
import KernovaCore
import KernovaLogging

/// What ``AppTerminationController`` reads from and asks of AppKit: the quit
/// Apple Event being handled, the running application that sent it, and the
/// termination it asks for and answers.
extension AppTerminationController {
    private static let adapterLogger = KernovaLogger(subsystem: "app.kernova", category: "AppTermination")

    /// A controller wired to the process's own Apple Event manager, running
    /// applications and `NSApp`.
    convenience init(viewModel: VMLibraryViewModel, residency: any QuitHosting) {
        self.init(
            viewModel: viewModel, residency: residency, pendingQuitEvent: Self.currentQuitEvent,
            terminate: {
                guard let application = NSApp as? KernovaApplication else {
                    Self.adapterLogger.log(.fault, "The shared application is not a KernovaApplication")
                    assertionFailure("The shared application is not a KernovaApplication")
                    return
                }
                application.beginTermination()
            },
            replyToTermination: { NSApp.reply(toApplicationShouldTerminate: $0) })
    }

    /// Whether `event` is the Standard Suite's quit.
    nonisolated static func isQuitEvent(_ event: NSAppleEventDescriptor) -> Bool {
        event.eventClass == AEEventClass(kCoreEventClass)
            && event.eventID == AEEventID(kAEQuitApplication)
    }

    /// The quit Apple Event `NSAppleEventManager` is handling, if the event it
    /// is handling is the Standard Suite's quit.
    ///
    /// A sender PID is stamped on an event as it is received, never on one
    /// built locally.
    static func currentQuitEvent() -> QuitEvent? {
        guard let event = NSAppleEventManager.shared().currentAppleEvent, isQuitEvent(event)
        else { return nil }
        let senderPID = event.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value
        return QuitEvent(
            senderPID: senderPID,
            senderBundleID: senderPID.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier })
    }
}

extension NSApplication.TerminateReply {
    init(_ reply: AppTerminationController.TerminationReply) {
        switch reply {
        case .cancel: self = .terminateCancel
        case .now: self = .terminateNow
        case .later: self = .terminateLater
        }
    }
}
