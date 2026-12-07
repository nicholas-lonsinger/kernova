#if canImport(Darwin) || os(Linux)
import Foundation
import KernovaX11Clipboard
import Testing

/// What the default path on a developer's guest does not reach: each row's input and expected bytes are assembled by
/// hand from the X11 protocol's encoding appendix, the BIG-REQUESTS specification and the authority file's layout.
@Suite("X11 wire")
struct X11WireTests {
    @Test("Bytes off the default path encode and decode as the specifications lay them out", arguments: Row.all)
    func row(_ row: Row) throws {
        #expect(try row.actual() == row.expected)
    }

    struct Row: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let actual: @Sendable () throws -> Outcome
        let expected: Outcome

        static let all: [Row] = [
            Row(
                testDescription: "a ChangeProperty longer than the core length field says carries the extended length",
                actual: {
                    .bytes(
                        X11Wire.encode(
                            .changeProperty(
                                X11Window(0x00E0_0002), property: X11Atom(0x1A2), type: X11Atom(0x1A3), format: 8,
                                append: false, data: Data(repeating: 0xAB, count: 262_144))))
                },
                // 6 + 65,536 units, plus 1 for the extended length's own 4 bytes: 65,543.
                expected: .bytes(
                    Data(
                        [
                            0x12, 0x00, 0x00, 0x00, 0x07, 0x00, 0x01, 0x00, 0x02, 0x00, 0xE0, 0x00, 0xA2, 0x01, 0x00,
                            0x00, 0xA3, 0x01, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00,
                        ] + [UInt8](repeating: 0xAB, count: 262_144)))),
            Row(
                testDescription: "a Window error is a packet of 32 bytes naming the request it refused",
                actual: {
                    let bytes = Data(
                        [0x00, 0x03, 0x2A, 0x00, 0x05, 0x00, 0xE0, 0x00, 0x00, 0x00, 0x12]
                            + [UInt8](repeating: 0, count: 21))
                    guard X11Wire.packetLength(header: bytes.prefix(8)) == 32 else { return .bytes(bytes) }
                    return .packet(X11Wire.packet(bytes, xfixesFirstEvent: 87))
                },
                expected: .packet(
                    .error(X11Error(code: 3, sequence: 42, value: 0x00E0_0005, minorOpcode: 0, majorOpcode: 18)))),
            Row(
                testDescription: "a SelectionRequest whose property is None is answered on its target",
                actual: { .bytes(try answerToObsoleteRequest()) },
                expected: .bytes(
                    Data([
                        // ChangeProperty(Replace) of 6 + 2 units: requestor 0x00400106, property and type
                        // UTF8_STRING (0x133), format 8, 5 bytes, "hello" and 3 bytes of padding.
                        0x12, 0x00, 0x08, 0x00, 0x06, 0x01, 0x40, 0x00, 0x33, 0x01, 0x00, 0x00, 0x33, 0x01, 0x00, 0x00,
                        0x08, 0x00, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00, 0x68, 0x65, 0x6C, 0x6C, 0x6F, 0x00, 0x00, 0x00,
                        // SendEvent of 11 units to the requestor, no propagation, empty mask: SelectionNotify at
                        // 0x00ABCDEF to the requestor, of CLIPBOARD (0x12C) to UTF8_STRING in UTF8_STRING.
                        0x19, 0x00, 0x0B, 0x00, 0x06, 0x01, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00,
                        0xEF, 0xCD, 0xAB, 0x00, 0x06, 0x01, 0x40, 0x00, 0x2C, 0x01, 0x00, 0x00, 0x33, 0x01, 0x00, 0x00,
                        0x33, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                    ]))),
            Row(
                testDescription: "an authority file's cookie for display 0, after another host's and another display's",
                actual: { .cookie(Xauthority.cookie(forDisplay: 0, in: authorityFile)?.data) },
                expected: .cookie(Data(repeating: 0x33, count: 16))),
        ]
    }

    enum Outcome: Equatable, Sendable {
        case bytes(Data)
        case packet(X11Packet)
        case cookie(Data?)
    }

    /// Entries, each a big-endian family, then address, number, name and data, each a big-endian length and its
    /// bytes: another host's cookie for display 0, this host's for display 1, and any host's for display 0.
    static let authorityFile = Data(
        [0x00, 0x00, 0x00, 0x04, 192, 168, 64, 2, 0x00, 0x01, 0x30] + magicCookie + [0x00, 0x10]
            + [UInt8](repeating: 0x11, count: 16)
            + [0x01, 0x00, 0x00, 0x06] + Array("fedora".utf8) + [0x00, 0x01, 0x31] + magicCookie + [0x00, 0x10]
            + [UInt8](repeating: 0x22, count: 16)
            + [0xFF, 0xFF, 0x00, 0x00, 0x00, 0x01, 0x30] + magicCookie + [0x00, 0x10]
            + [UInt8](repeating: 0x33, count: 16))

    private static let magicCookie: [UInt8] = [0x00, 0x12] + Array("MIT-MAGIC-COOKIE-1".utf8)

    /// The bytes an engine whose publication of "hello" owns CLIPBOARD writes when a client asks it for UTF8_STRING
    /// with property None, its event assembled by hand: atoms numbered from 300 in ``X11Atoms/names``' order.
    static func answerToObsoleteRequest() throws -> Data {
        let atoms = try #require(X11Atoms(interned: X11Atoms.names.indices.map { X11Atom(UInt32(300 + $0)) }))
        var engine = X11SelectionEngine(
            setup: X11Setup(
                root: X11Window(0x3C5), resourceBase: 0x00E0_0000, resourceMask: 0x001F_FFFF,
                maximumRequestBytes: 16_777_212, xfixes: 138, atoms: atoms, requestsSent: 30))
        // CreateWindow, SelectSelectionInput and GetSelectionOwner are requests 31 to 33; nothing owns CLIPBOARD.
        _ = engine.handle(.start)
        _ = engine.handle(.packet(.reply(sequence: 33, reply([0x01, 0x00, 0x21, 0x00]))))
        // CreateWindow 0x00E00002 and the append its PropertyNotify answers are requests 34 and 35.
        let utf8 = X11Atom(0x133)
        _ = engine.handle(.publish(id: 1, concealed: false, offered: [.init(target: utf8, item: 0, representation: 0)]))
        _ = engine.handle(
            .packet(
                X11Wire.packet(
                    Data(
                        [
                            0x1C, 0x00, 0x23, 0x00, 0x02, 0x00, 0xE0, 0x00, 0x30, 0x01, 0x00, 0x00, 0xEF, 0xCD, 0xAB,
                            0x00,
                        ]
                            + [UInt8](repeating: 0, count: 16)),
                    xfixesFirstEvent: 87)))
        // SetSelectionOwner and GetSelectionOwner are requests 36 and 37: the publication's window owns.
        _ = engine.handle(
            .packet(.reply(sequence: 37, reply([0x01, 0x00, 0x25, 0x00, 0, 0, 0, 0, 0x02, 0x00, 0xE0, 0x00]))))
        let request = Data(
            [
                0x1E, 0x00, 0x25, 0x00, 0xEF, 0xCD, 0xAB, 0x00, 0x02, 0x00, 0xE0, 0x00, 0x06, 0x01, 0x40, 0x00,
                0x2C, 0x01, 0x00, 0x00, 0x33, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            ])
        let asked = engine.handle(.packet(X11Wire.packet(request, xfixesFirstEvent: 87)))
        guard case .pull(let id, _, _, _)? = asked.first else { return Data() }
        return engine.handle(.pulled(id: id, Data("hello".utf8))).reduce(into: Data()) { bytes, output in
            if case .request(let request) = output { bytes += X11Wire.encode(request) }
        }
    }

    /// A reply of 32 bytes beginning with `head`.
    private static func reply(_ head: [UInt8]) -> Data {
        Data(head + [UInt8](repeating: 0, count: 32 - head.count))
    }
}
#endif
