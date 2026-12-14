import Foundation
import KernovaTestSupport
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

@Suite("AttachmentFileMonitor", .caseScoped)
@MainActor
struct AttachmentFileMonitorTests {
    private let scratch = TestScratchDirectory(prefix: "AttachmentMonitorTests")

    /// How a tracked item leaves its path.
    enum Departure: CaseIterable, CustomStringConvertible {
        case fileDeleted, fileRenamed, directoryDeleted

        var description: String {
            switch self {
            case .fileDeleted: "a file deleted"
            case .fileRenamed: "a file renamed away"
            case .directoryDeleted: "a shared folder deleted"
            }
        }
    }

    @Test("An item that leaves its path reads missing with no trigger but its own watch", arguments: Departure.allCases)
    func departureFlipsTheBadge(_ departure: Departure) async throws {
        try FileManager.default.createDirectory(at: scratch.url, withIntermediateDirectories: true)
        let item = scratch.url.appendingPathComponent("item")
        switch departure {
        case .fileDeleted, .fileRenamed:
            try Data("disk".utf8).write(to: item)
        case .directoryDeleted:
            try FileManager.default.createDirectory(at: item, withIntermediateDirectories: false)
        }

        let path = item.path(percentEncoded: false)
        let monitor = AttachmentFileMonitor(hostNotifications: .isolated())
        await monitor.setPaths([path: nil])
        #expect(monitor.existsByPath[path] == true)

        switch departure {
        case .fileDeleted, .directoryDeleted:
            try FileManager.default.removeItem(at: item)
        case .fileRenamed:
            try FileManager.default.moveItem(at: item, to: scratch.url.appendingPathComponent("renamed"))
        }

        try await waitForChange { !monitor.exists(path) }
    }
}
