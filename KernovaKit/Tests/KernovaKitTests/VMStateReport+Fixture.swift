import Foundation
import KernovaCommandModel

extension VMStateReport {
    /// A VM that is `status` with nothing else to report, whose guest's
    /// address reads `address`.
    static func only(_ status: VMStatus, address: GuestAddressReading = .notRunning) -> VMStateReport {
        VMStateReport(
            status: status, failureMessage: nil, operation: nil, owed: [], session: nil, network: nil,
            agentStatus: nil, address: address)
    }
}

extension VMSummary {
    /// The VM `name` names, `status` with nothing else to report.
    init(id: UUID = UUID(), name: String, status: VMStatus, address: GuestAddressReading = .notRunning) {
        self.init(id: id, name: name, state: .only(status, address: address))
    }
}
