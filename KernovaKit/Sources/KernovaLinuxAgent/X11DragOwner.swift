#if os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaAgentCore
import KernovaAgentRuntime
import KernovaItemTransfer
import KernovaLogging
import KernovaSynchronization
import KernovaWire
import KernovaX11Clipboard

/// DRAG's owner on the session peer of a desktop with an X11 display: ``X11DragOut`` over that display's
/// `XdndSelection`, on a connection of its own (``X11FeatureLink``). A connect that fails advertises DRAG absent
/// `MISSING_OS_COMPONENT` for the life of the process.
final class X11DragOwner: Sendable {
    private static let logger = KernovaLogger(subsystem: "app.kernova.agent", category: "DragOut")

    private struct Live: Sendable {
        let selection: X11SelectionClipboard
        let drag: X11DragOut
    }

    private let link: X11FeatureLink<Live>
    private let connectionLost: @MainActor @Sendable () -> Void
    private let inbox = MainActorInbox()

    /// The owner of the drags of `display`; `connectionLost` hears once that a connection it made ended, unless
    /// ``close(then:)`` ended it.
    init(display: X11Display, connectionLost: @escaping @MainActor @Sendable () -> Void) {
        link = X11FeatureLink(
            display: display, name: "Drag out", label: "app.kernova.agent.drag", logger: Self.logger)
        self.connectionLost = connectionLost
    }

    /// DRAG's owner on the session peer's connection, calling into it through `calls`.
    func owner(calls: PeerItemCalls) -> DragFeatureOwner<Void> {
        DragFeatureOwner(
            items: ItemFeatureOwner(
                usable: { [self] peer in
                    let usable = peer != nil
                    link.input { [self] in self.usable(usable, calls: calls) }
                },
                events: { [self] _, event in
                    guard case .offerEnded(_, .local, let token, _) = event else { return }
                    link.input { [self] in
                        link.event { live in inbox.send { live.drag.offerEnded(token) } }
                    }
                },
                content: { [self] _, request, _ in
                    guard let live = link.built else {
                        return .failure(WireError(.itemRepresentationUnavailable, debugDetail: "no drag offered it"))
                    }
                    return live.drag.content(request)
                }),
            takes: { [self] _, event in link.input { [self] in self.take(event) } })
    }

    /// For a process ending: closes the connection, once an input before it is done, and calls `completion`; at once
    /// with no connection.
    func close(then completion: @escaping @Sendable () -> Void) {
        link.close(
            { live, done in
                Task { @MainActor in
                    await live.selection.close()
                    done()
                }
            }, then: completion)
    }

    // MARK: - The inputs, on the queue

    private func usable(_ usable: Bool, calls: PeerItemCalls) {
        link.usable(
            usable,
            changed: { live in inbox.send { live.drag.setUsable(usable) } },
            absent: { reason in
                calls.report(.drag(.absent(.missingOsComponent, debugDetail: reason)))
            },
            connected: { connection in
                let connectionLost = connectionLost
                return {
                    let selection = X11SelectionClipboard(
                        dragSelectionOf: connection, connectionLost: connectionLost)
                    let drag = X11DragOut(selection: selection, peer: calls)
                    return (Live(selection: selection, drag: drag), { drag.setUsable(true) })
                }
            })
    }

    private func take(_ event: DragTakeEvent) {
        link.event { live in
            switch event {
            case .requested(let id, let token): inbox.send { live.drag.take(id, token: token) }
            case .cancelled(let id): inbox.send { live.drag.cancelled(id) }
            // The host sends a catcher's controls, and this side has none; the rest are the host's.
            case .control, .report, .ended: break
            }
        }
    }
}
#endif
