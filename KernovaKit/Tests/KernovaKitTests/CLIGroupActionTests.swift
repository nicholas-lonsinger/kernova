import ArgumentParser
import Foundation
import KernovaCommandModel
import KernovaTestSupport
import Testing

@testable import KernovaCLICore

/// `kernova start|suspend|stop --smart-group|--folder`: what the line means,
/// what crosses the wire, what is printed, and what the tool exits with.
@Suite("CLI group actions", .caseScoped)
struct CLIGroupActionTests {
    private func parse(_ arguments: [String]) throws -> ParsableCommand {
        try KernovaCommand.parseAsRoot(arguments)
    }

    private func summary(_ name: String, status: VMStatus = .running) -> VMSummary {
        VMSummary(name: name, status: status)
    }

    /// One VM of each outcome a group start can report, in that order.
    private var mixedReport: VMGroupActionReport {
        let prompt = ConfirmationPrompt(
            kind: .startBesideSharedMachineIdentity, title: "Start \u{201C}Twin\u{201D} with a Duplicate Machine ID?",
            message: "\u{201C}Twin\u{201D} has the same machine ID as \u{201C}Live\u{201D}, which is active.",
            confirmTitle: "Start", dismissTitle: "Cancel")
        return VMGroupActionReport(
            action: .start, groupKind: .folder, groupID: UUID(), groupName: "Lab",
            results: [
                VMGroupActionResult(vm: summary("Web"), outcome: .done(verb: .start)),
                VMGroupActionResult(vm: summary("Paused"), outcome: .done(verb: .resume)),
                VMGroupActionResult(vm: summary("Up"), outcome: .passedOver(reason: .state(standing: "running"))),
                VMGroupActionResult(
                    vm: summary("Fresh", status: .initialBoot), outcome: .passedOver(reason: .guestSetup)),
                VMGroupActionResult(
                    vm: summary("Twin", status: .stopped),
                    outcome: .needsAnswer(verb: .start, question: .confirmationRequired(prompt: prompt))),
                VMGroupActionResult(
                    vm: summary("Third", status: .stopped),
                    outcome: .failed(
                        error: .operationFailed(
                            verb: .start, title: nil, message: "macOS allows at most two.", recovery: nil))),
            ])
    }

    // MARK: - Parsing

    @Test("start, suspend, stop and restart take a group in place of a VM, and send one group action")
    func groupTargetsParse() throws {
        let lab = VMGroupReference(.folder, named: "Lab")
        let linuxLab = VMGroupReference(.smartGroup, named: "Linux Lab")
        let cases: [([String], VMCommandRequest.Verb)] = [
            (["start", "--folder", "Lab"], .groupAction(.start, group: lab, timeout: nil)),
            (["suspend", "--smart-group", "Linux Lab"], .groupAction(.suspend, group: linuxLab, timeout: nil)),
            (["stop", "--folder", "Lab"], .groupAction(.stop, group: lab, timeout: nil)),
            (["stop", "--folder", "Lab", "--timeout", "2.5"], .groupAction(.stop, group: lab, timeout: 2.5)),
            (["restart", "--smart-group", "Linux Lab"], .groupAction(.restart, group: linuxLab, timeout: nil)),
            (
                ["restart", "--smart-group", "Linux Lab", "--timeout", "30"],
                .groupAction(.restart, group: linuxLab, timeout: 30)
            ),
        ]
        for (line, expected) in cases {
            let command = try #require(try parse(line) as? any VerbCommand)
            #expect(try command.verb() == expected, "\(line)")
        }
    }

    // MARK: - Output

    @Test("--quiet prints the names of the VMs the action was done to")
    func quietPrintsTheDoneNames() throws {
        #expect(try GroupActionOutput.render(mixedReport, format: .table, quiet: true) == "Web\nPaused")
    }

    @Test("JSON output is the report itself, the wire's own schema")
    func jsonOutputIsTheReport() throws {
        let report = mixedReport
        let json = try GroupActionOutput.render(report, format: .json, quiet: false)

        #expect(try JSONDecoder().decode(VMGroupActionReport.self, from: Data(json.utf8)) == report)
        #expect(json.contains(#""done" : {"#))
        #expect(json.contains(#""needsAnswer" : {"#))
        #expect(json.contains(#""groupName" : "Lab""#))
    }

    @Test("Each outcome encodes in one stable shape: a reason carrying nothing is its bare name")
    func outcomeJSONShape() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let no = CommandErrorDTO.invalidArgument(message: "No.")
        let expected: [(VMGroupActionOutcome, String)] = [
            (.done(verb: .start), #"{"done":{"verb":"start"}}"#),
            (.asked(verb: .stop), #"{"asked":{"verb":"stop"}}"#),
            (
                .withdrawn(verb: .restart, message: "Gone."),
                #"{"withdrawn":{"message":"Gone.","verb":"restart"}}"#
            ),
            (
                .passedOver(reason: .state(standing: "stopped")),
                #"{"passedOver":{"reason":{"state":{"standing":"stopped"}}}}"#
            ),
            (.passedOver(reason: .guestSetup), #"{"passedOver":{"reason":"guestSetup"}}"#),
            (.passedOver(reason: .cancelled), #"{"passedOver":{"reason":"cancelled"}}"#),
            (.passedOver(reason: .removed), #"{"passedOver":{"reason":"removed"}}"#),
            (.passedOver(reason: .leftGroup), #"{"passedOver":{"reason":"leftGroup"}}"#),
            (
                .passedOver(reason: .refused(error: no)),
                #"{"passedOver":{"reason":{"refused":{"error":{"invalidArgument":{"message":"No."}}}}}}"#
            ),
            (
                .needsAnswer(verb: .resume, question: no),
                #"{"needsAnswer":{"question":{"invalidArgument":{"message":"No."}},"verb":"resume"}}"#
            ),
            (.failed(error: no), #"{"failed":{"error":{"invalidArgument":{"message":"No."}}}}"#),
        ]
        for (outcome, json) in expected {
            #expect(String(decoding: try encoder.encode(outcome), as: UTF8.self) == json)
            #expect(try JSONDecoder().decode(VMGroupActionOutcome.self, from: Data(json.utf8)) == outcome)
        }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(VMGroupActionOutcome.self, from: Data(#"{"passedOver":{"reason":"busy"}}"#.utf8))
        }

        let id = try #require(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        let report = VMGroupActionReport(
            action: .stop, groupKind: .smartGroup, groupID: id, groupName: "Running",
            results: [
                VMGroupActionResult(
                    vm: VMSummary(id: id, name: "Web", status: .stopped, address: .notRunning),
                    outcome: .passedOver(reason: .state(standing: "stopped")))
            ])
        let reportJSON = String(decoding: try encoder.encode(report), as: UTF8.self)
        #expect(
            reportJSON
                == #"{"action":"stop","groupID":"11111111-2222-3333-4444-555555555555","groupKind":"smartGroup","#
                + #""groupName":"Running","results":[{"outcome":{"passedOver":{"reason":{"state":{"standing":"stopped"}}}},"#
                + #""vm":{"id":"11111111-2222-3333-4444-555555555555","name":"Web","#
                + #""state":{"address":{"state":"notRunning"},"owed":[],"status":"stopped"}}}]}"#)
    }

    // MARK: - Exit

    @Test("A VM left undone exits 10 naming how many; skipped-by-state and done exit 0")
    func exitCodes() throws {
        let failure = try #require(GroupActionOutput.failure(mixedReport))
        #expect(failure.code == .groupIncomplete)
        #expect(failure.code.rawValue == 10)
        #expect(failure.message == "Couldn\u{2019}t start 2 virtual machines in \u{201C}Lab\u{201D}.")

        let complete = VMGroupActionReport(
            action: .stop, groupKind: .smartGroup, groupID: UUID(), groupName: "Running",
            results: [
                VMGroupActionResult(vm: summary("Web"), outcome: .asked(verb: .stop)),
                VMGroupActionResult(
                    vm: summary("Off", status: .stopped), outcome: .passedOver(reason: .state(standing: "stopped"))),
                VMGroupActionResult(
                    vm: summary("Busy"),
                    outcome: .passedOver(reason: .refused(error: .busy(vm: summary("Busy"), operation: "suspending")))),
            ])
        #expect(GroupActionOutput.failure(complete) == nil)
        #expect(complete.undone.isEmpty)

        let one = VMGroupActionReport(
            action: .suspend, groupKind: .folder, groupID: UUID(), groupName: "Lab",
            results: [
                VMGroupActionResult(
                    vm: summary("Web"),
                    outcome: .failed(
                        error: .operationFailed(verb: .suspend, title: nil, message: "No.", recovery: nil)))
            ])
        #expect(
            GroupActionOutput.failure(one)?.message
                == "Couldn\u{2019}t suspend 1 virtual machine in \u{201C}Lab\u{201D}.")
    }
}
