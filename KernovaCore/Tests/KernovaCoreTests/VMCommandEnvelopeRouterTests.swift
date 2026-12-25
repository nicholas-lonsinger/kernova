import Foundation
import KernovaCommandModel
import KernovaTestSupport
import KernovaTransferProgress
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

/// A stand-in for a wire transport: it encodes a request, has the router
/// decode, answer and encode it as `VMCommandSocketListener` does, and decodes
/// what comes back — the same round trip a transport makes, with no transport.
@MainActor
private struct TestTransport {
    let router: VMCommandEnvelopeRouter

    func send(_ verb: VMCommandRequest.Verb) async throws -> VMCommandResponse {
        try await sendRaw(JSONEncoder().encode(VMCommandRequest(verb: verb)))
    }

    func sendRaw(_ bytes: Data) async throws -> VMCommandResponse {
        let answer: VMCommandResponse
        switch router.decode(bytes) {
        case .failure(let refusal):
            answer = VMCommandResponse(result: .refused(refusal))
        case .success(let request):
            answer = await router.respond(to: request)
        }
        return try JSONDecoder().decode(VMCommandResponse.self, from: router.encode(answer))
    }
}

extension VMCommandResponse {
    /// The refusal this response carries, or `nil` when the verb succeeded —
    /// what a client reads matching `.failure` on ``result``, as the CLI does.
    fileprivate var failure: CommandErrorDTO? {
        guard case .failure(let error) = result else { return nil }
        return error
    }
}

/// The wire boundary driven end to end against the real command core: a client
/// that can only speak bytes gets the same verbs, the same refusals, and the
/// same consent semantics as the in-process UI.
@Suite("VM Command Envelope Router Tests", .serialized, .caseScoped)
@MainActor
struct VMCommandEnvelopeRouterTests {
    private let preferences = makeTestPreferences()
    private let scratch = TestScratchDirectory(prefix: "VMCommandEnvelopeRouterTests")

    @MainActor
    private struct Harness {
        let wired: WiredCommandCore
        let transport: TestTransport

        var library: VMLibrary { wired.library }
        var storage: MockVMStorageService { wired.storage }
        var authority: MockSandboxSourceAuthority { wired.authority }
    }

    private func makeTransport(over core: VMCommandCore) -> TestTransport {
        TestTransport(router: VMCommandEnvelopeRouter(commands: core))
    }

    private func makeHarness(
        installService: any MacOSInstallProviding = MockMacOSInstallService(),
        virtualization: any VirtualizationProviding = MockVirtualizationService(),
        usbAccessoryPassthrough: USBAccessoryPassthrough = .unavailable(.needsEntitlement),
        clock: any EngineClock = makePlatformEngineClock()
    ) -> Harness {
        let wired = WiredCommandCore(
            virtualization: virtualization, installService: installService,
            usbAccessoryPassthrough: usbAccessoryPassthrough,
            preferences: preferences, clock: clock)
        return Harness(wired: wired, transport: makeTransport(over: wired.core))
    }

    @discardableResult
    private func makeInstance(
        in harness: Harness, name: String = "Wired", lifecycle: VMLifecycle = .stopped,
        guestOS: VMGuestOS = .linux, hostState: VMHostState = VMHostState(),
        mutate: (inout VMConfiguration) -> Void = { _ in }
    ) -> VMInstance {
        harness.wired.register(
            name: name, lifecycle: lifecycle, guestOS: guestOS, hostState: hostState, mutate: mutate)
    }

    private func externalPath(_ suffix: String) -> String {
        scratch.url
            .appendingPathComponent("\(UUID().uuidString)-\(suffix)")
            .path(percentEncoded: false)
    }

    // MARK: - Reads

    @Test("A request in the vocabulary before MAC address step routes is refused as another version")
    func requestOfThePreMACRouteVocabularyIsRefused() async throws {
        let harness = makeHarness()
        let request = Data(#"{"protocolVersion":13,"verb":{"list":{}}}"#.utf8)

        let response = try await harness.transport.sendRaw(request)

        #expect(
            response.result
                == .refused(.unsupportedProtocolVersion(peer: 13, expected: VMCommandRequest.currentProtocolVersion)))
    }

    // MARK: - Quit

    @Test("A quit that is called off is answered with the failure that called it off")
    func calledOffQuitAnswersItsFailure() async throws {
        let harness = makeHarness()
        let ended = VMOutcome()
        ended.resolve(.failure(CommandError.operationFailed(verb: .quit, message: "Not suspended.")))
        harness.wired.core.requestQuit = { .accepted(ended) }

        let response = try await harness.transport.send(.quit)

        #expect(response.failure == .operationFailed(verb: .quit, message: "Not suspended.", recovery: nil))
    }

    // MARK: - Refusals

    @Test("A destructive verb with no consent comes back as the prompt to gather")
    func consentCrossesTheWire() async throws {
        let harness = makeHarness()
        let instance = makeInstance(in: harness, name: "Doomed")

        let refused = try await harness.transport.send(
            .delete(.id(instance.id), permanently: false, consent: .none))

        guard case .confirmationRequired(let prompt)? = refused.failure else {
            Issue.record("expected a consent refusal, got \(String(describing: refused.failure))")
            return
        }
        #expect(prompt.kind == .deleteVM)
        #expect(prompt.confirmTitle == "Move to Trash")
        #expect(prompt.dismissTitle == "Cancel")
        #expect(harness.library.instances.count == 1)
        #expect(harness.storage.deleteVMBundleCallCount == 0)

        let confirmed = try await harness.transport.send(
            .delete(.id(instance.id), permanently: false, consent: .all))

        #expect(confirmed.result == .ok)
        #expect(harness.library.instances.isEmpty)
    }

    @Test(
        "A rename of a VM or a snapshot to nothing but whitespace is refused and renames nothing",
        arguments: ["", "   ", "\n\t "])
    func aRenameWithoutANameIsRefused(name: String) async throws {
        let harness = makeHarness()
        let snapshot = VMSnapshot(name: "Baseline", kind: .cold, macAddress: nil)
        let instance = harness.wired.register(name: "Wired", snapshots: [snapshot])
        func isInvalidArgument(_ response: VMCommandResponse) -> Bool {
            guard case .invalidArgument? = response.failure else { return false }
            return true
        }

        let vm = try await harness.transport.send(.rename(.id(instance.id), newName: name))
        let renamedSnapshot = try await harness.transport.send(
            .renameSnapshot(.id(instance.id), snapshot: snapshot.id, newName: name))

        #expect(isInvalidArgument(vm), "\(String(describing: vm.failure))")
        #expect(isInvalidArgument(renamedSnapshot), "\(String(describing: renamedSnapshot.failure))")
        #expect(instance.name == "Wired")
        #expect(harness.storage.bundles[instance.bundleURL]?.name == "Wired")
        #expect(instance.snapshotManifest.snapshots.map(\.name) == ["Baseline"])
    }

    // MARK: - Envelope

    @Test("A peer speaking another version of the vocabulary is refused")
    func foreignProtocolVersionIsRefused() async throws {
        let virtualization = MockVirtualizationService()
        let harness = makeHarness(virtualization: virtualization)
        let instance = makeInstance(in: harness)
        var request = VMCommandRequest(
            verb: .start(.id(instance.id), recovery: false, consent: .none))
        request.protocolVersion = VMCommandRequest.currentProtocolVersion + 1

        let response = try await harness.transport.sendRaw(try JSONEncoder().encode(request))

        #expect(
            response.result
                == .refused(
                    .unsupportedProtocolVersion(
                        peer: VMCommandRequest.currentProtocolVersion + 1,
                        expected: VMCommandRequest.currentProtocolVersion)))
        #expect(virtualization.startCallCount == 0)
    }

    // MARK: - Configuration

    @Test("The keyspace, a read and a write each cross the wire as their own payload")
    func configurationVerbsCrossTheWire() async throws {
        let harness = makeHarness()
        let instance = makeInstance(
            in: harness, name: "Alpha", guestOS: .macOS, hostState: VMHostState(clipboardSharingEnabled: true)
        ) {
            $0.cpuCount = 4
        }

        #expect(
            try await harness.transport.send(.configurationKeys).result
                == .configurationKeys(VMConfigurationKeyRegistry.keys.map(\.descriptor)))

        #expect(
            try await harness.transport.send(.configuration(.name("Alpha"), keys: ["cpus"])).result
                == .configuration([ConfigurationEntry(key: "cpus", value: "4")]))

        let assignments = [
            ConfigurationEntry(key: "cpus", value: "3"),
            ConfigurationEntry(key: "clipboard.passthrough", value: "true"),
        ]
        // The consent travels with the write: without it, the passthrough the
        // batch turns on is refused and nothing is written.
        let refused = try await harness.transport.send(
            .setConfiguration(.name("Alpha"), assignments: assignments, consent: .none))
        guard case .confirmationRequired(let prompt)? = refused.failure else {
            Issue.record("expected a consent refusal, got \(String(describing: refused.failure))")
            return
        }
        #expect(prompt.kind == .enableClipboardPassthrough)
        #expect(instance.configuration.cpuCount == 4)

        #expect(
            try await harness.transport.send(
                .setConfiguration(.name("Alpha"), assignments: assignments, consent: .all)
            ).result == .configuration(assignments))
        #expect(instance.configuration.cpuCount == 3)
        #expect(instance.hostState.clipboardPassthroughEnabled)
    }

    @Test("A share add crosses the wire as the path the client named and its flag")
    func shareAddCrossesTheWire() async throws {
        let harness = makeHarness()
        let instance = makeInstance(in: harness, name: "Alpha")
        let folder = externalPath("Asked")
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)

        #expect(
            try await harness.transport.send(
                .editSharedDirectory(.name("Alpha"), .add(path: folder, readOnly: true))
            ).result == .ok)

        // The grant the path needs belongs to the verb, not to the wire: the
        // router hands the string over untouched.
        #expect(harness.authority.requests.map(\.source) == [.sharedDirectory])
        // A URL for an existing folder spells it with a trailing separator, so
        // the paths compare as folders.
        #expect(harness.authority.requestedURLs.map(FileIdentity.spelling) == [folder])
        #expect(
            instance.configuration.sharedDirectories?.map { FileIdentity.spelling(URL(fileURLWithPath: $0.path)) }
                == [folder])
        #expect(instance.configuration.sharedDirectories?.map(\.readOnly) == [true])
    }
}
