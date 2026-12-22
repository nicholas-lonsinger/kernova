#if os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaAgentCore
import KernovaAgentRuntime
import KernovaClipboardItems
import KernovaFUSE
import KernovaItemTransfer
import KernovaLogging
import KernovaStaging
import KernovaSynchronization
import KernovaWire
import KernovaX11Clipboard

/// CLIPBOARD's owner on the session peer of a desktop with an X11 display: the session peer's clipboard over that
/// display's CLIPBOARD, on a connection of its own (``X11FeatureLink``), with the folder the host's files are pasted
/// from, mounted as it connects. A connect that fails advertises CLIPBOARD absent `MISSING_OS_COMPONENT` for the life
/// of the process; a mount that fails leaves the host's files unpublished.
final class X11ClipboardOwner: Sendable {
    private static let logger = KernovaLogger(subsystem: "app.kernova.agent", category: "Clipboard")

    private let stagingRoot: ProcessStagingRoot
    /// Where the folder of the host's files is mounted; nil where no runtime directory says.
    private let folderParent: URL?
    private let connectionLost: @MainActor @Sendable () -> Void
    private let folderLost: @Sendable () -> Void
    private let link: X11FeatureLink<Live>
    private let inbox = MainActorInbox()
    private let state = Locked(State())

    private struct State: Sendable {
        /// The host's latest policy, for the owner the connect builds.
        var policy: PolicySnapshot?
        /// Whether the session owns the console, likewise.
        var onConsole = false
    }

    /// The display's clipboard, the session peer's over it, that one's owner, and the folder of the host's files.
    private struct Live: Sendable {
        let clipboard: X11SelectionClipboard
        let peer: SessionPeerClipboard
        let owner: ItemFeatureOwner<Void>
        let folder: ClipboardFolder?
    }

    /// The owner of the clipboard of `display`, landing the host's representations under `stagingRoot`, and pasting
    /// its files from a folder mounted under `folderParent`. `connectionLost` hears once that a connection it made
    /// ended, unless ``close(then:)`` ended it, and `folderLost` that the folder's mount did.
    init(
        display: X11Display, stagingRoot: ProcessStagingRoot, folderParent: URL?,
        connectionLost: @escaping @MainActor @Sendable () -> Void, folderLost: @escaping @Sendable () -> Void
    ) {
        self.stagingRoot = stagingRoot
        self.folderParent = folderParent
        self.connectionLost = connectionLost
        self.folderLost = folderLost
        link = X11FeatureLink(
            display: display, name: "Clipboard sharing", label: "app.kernova.agent.clipboard", logger: Self.logger)
    }

    /// CLIPBOARD's owner on the session peer's connection, calling into it and reporting through `calls`.
    func owner(calls: PeerItemCalls) -> ItemFeatureOwner<Void> {
        ItemFeatureOwner(
            usable: { [self] usable in
                let usable = usable != nil
                link.input { [self] in self.usable(usable, calls: calls) }
            },
            events: { [self] _, event in link.input { [self] in link.event { live in live.owner.events((), event) } } },
            content: { [self] id, request, representation in
                guard let live = link.built else {
                    return .failure(WireError(.itemRepresentationUnavailable, debugDetail: "no clipboard offered it"))
                }
                return live.owner.content(id, request, representation)
            },
            policy: { [self] policy in link.input { [self] in self.policy(policy) } })
    }

    /// Whether the session owns the console now: only then does this side offer.
    func consoleChanged(_ onConsole: Bool) {
        link.input { [self] in
            state.withLock { $0.onConsole = onConsole }
            if let peer = link.built?.peer { inbox.send { peer.setOnConsole(onConsole) } }
        }
    }

    /// For a process ending: gives the display's CLIPBOARD up and closes the connection, once an input before it is
    /// done, then unmounts the folder, then removes what the clipboard staged, whose files nothing outside the process
    /// names once the folder is gone, and calls `completion`; at once with no connection, which staged nothing.
    func close(then completion: @escaping @Sendable () -> Void) {
        link.close(
            { [self] live, done in
                Task { @MainActor in
                    await live.clipboard.close()
                    let finish: @Sendable () -> Void = { [self] in
                        link.input { [self] in
                            stagingRoot.remove()
                            done()
                        }
                    }
                    guard let folder = live.folder else { return finish() }
                    folder.close(then: finish)
                }
            }, then: completion)
    }

    // MARK: The inputs, on the queue

    private func usable(_ usable: Bool, calls: PeerItemCalls) {
        link.usable(
            usable,
            changed: { live in live.owner.usable(usable ? () : nil) },
            absent: { reason in calls.report(.clipboard(.absent(.missingOsComponent, debugDetail: reason))) },
            connected: { connection in
                let folder = mountFolder()
                return { [self] in build(over: connection, folder: folder, calls: calls) }
            })
    }

    private func policy(_ policy: PolicySnapshot) {
        state.withLock { $0.policy = policy }
        link.built?.owner.policy(policy)
    }

    /// The folder the host's files are pasted from, mounted under ``folderParent``, or why there is none, logged.
    private func mountFolder() -> Result<ClipboardFolder, ClipboardFilesAbsence> {
        guard let folderParent else {
            Self.logger.log(.notice, "Files copied on the host can't be pasted: XDG_RUNTIME_DIR is not set")
            return .failure(.mountFailed)
        }
        do throws(FUSEMountFailure) {
            return .success(try ClipboardFolder.mount(under: folderParent, ended: folderLost))
        } catch {
            Self.logger.log(
                .notice,
                "Files copied on the host can't be pasted: the clipboard folder was not mounted: \(error.detail, privacy: .public)"
            )
            return .failure(error.cause == .helperMissing ? .fuseMissing : .mountFailed)
        }
    }

    /// The clipboard over `connection`, its files pasted from `folder`, or not for the absence it holds, and what
    /// hands it the policy and console state the queue holds, then the link.
    @MainActor
    private func build(
        over connection: X11Connection, folder: Result<ClipboardFolder, ClipboardFilesAbsence>, calls: PeerItemCalls
    ) -> (Live, start: @MainActor () -> Void) {
        let files: ClipboardFiles =
            switch folder {
            case .success(let folder): .folder(folder)
            case .failure(let absence): .absent(absence)
            }
        let clipboard = X11SelectionClipboard(
            connection: connection, stagingRoot: stagingRoot, files: files, connectionLost: connectionLost)
        let peer = SessionPeerClipboard(clipboard: clipboard, stagingRoot: stagingRoot, logger: Self.logger)
        let owner = peer.owner(calls: calls)
        let live = Live(clipboard: clipboard, peer: peer, owner: owner, folder: try? folder.get())
        return (
            live,
            { [self] in
                let (policy, onConsole) = state.withLock { ($0.policy, $0.onConsole) }
                peer.setOnConsole(onConsole)
                if let policy { owner.policy(policy) }
                owner.usable(())
            }
        )
    }
}
#endif
