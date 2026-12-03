import Foundation
import KernovaCommandModel
import KernovaLogging

/// A group header's Start All, Suspend All, Stop All and Restart All.
extension VMLibraryViewModel {
    /// How many of the VMs in `group` each action acts on now, `nil` when the
    /// library's groups cannot be read.
    package func groupActionCounts(for group: VMGroupReference) -> [VMGroupAction: Int]? {
        do {
            return try commandsLeavingEditsOpen.concernedCounts(in: group)
        } catch {
            Self.logger.log(
                .notice,
                "No group action counts for '\(group.name, privacy: .public)': \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }

    /// Takes `action` on every VM in `group`, then puts one account of every VM
    /// it left undone on screen.
    ///
    /// Through ``VMCommandCore`` rather than the in-app ``start(_:bootIntoRecovery:)``:
    /// a group action selects and focuses nothing, and raises no question
    /// per VM — the VMs whose own verb would ask are in that one account.
    package func performGroupAction(_ action: VMGroupAction, on group: VMGroupReference) async {
        let report: VMGroupActionReport
        do {
            report = try await verbs().groupAction(action, on: group, timeout: nil, catchingUp: false)
        } catch let failure as CommandError {
            surfaceUnawaitedFailure(failure)
            return
        } catch {
            present(error, about: .library)
            return
        }
        guard !report.undone.isEmpty else { return }
        surfaceError(report.undoneMessage(in: .app), title: report.undoneTitle, about: .library)
    }
}
