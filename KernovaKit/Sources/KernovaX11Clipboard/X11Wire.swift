#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// An X11 window; 0 is None.
public struct X11Window: Hashable, Sendable {
    public let rawValue: UInt32

    public init(_ rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let none = X11Window(0)
}

/// An X11 atom; 0 is None.
public struct X11Atom: Hashable, Sendable {
    public let rawValue: UInt32

    public init(_ rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let none = X11Atom(0)
    /// Predefined `ATOM`.
    public static let atom = X11Atom(4)
    /// Predefined `INTEGER`.
    public static let integer = X11Atom(19)
}

/// A request this client sends, as the X11 protocol encodes it in LSB-first byte order (``X11Wire/encode(_:)``).
public enum X11Request: Hashable, Sendable {
    /// `CreateWindow`: an `InputOnly` 1×1 child of `parent`, never mapped, selecting `eventMask`.
    case createWindow(X11Window, parent: X11Window, eventMask: UInt32)
    /// `ChangeWindowAttributes` of this client's event mask on a window, which another client may have created.
    case selectInput(X11Window, eventMask: UInt32)
    case destroyWindow(X11Window)
    case internAtom(String)
    case changeProperty(X11Window, property: X11Atom, type: X11Atom, format: UInt8, append: Bool, data: Data)
    case deleteProperty(X11Window, property: X11Atom)
    /// `GetProperty` of any type, from offset 0, reading at most `longLength` 4-byte units.
    case getProperty(X11Window, property: X11Atom, delete: Bool, longLength: UInt32)
    case setSelectionOwner(X11Window, selection: X11Atom, time: UInt32)
    case getSelectionOwner(X11Atom)
    case convertSelection(requestor: X11Window, selection: X11Atom, target: X11Atom, property: X11Atom, time: UInt32)
    /// `SendEvent` of a `SelectionNotify` to `requestor`, which created the window: no propagation, empty mask.
    case sendSelectionNotify(requestor: X11Window, time: UInt32, selection: X11Atom, target: X11Atom, property: X11Atom)
    case queryExtension(String)
    /// XFIXES `QueryVersion`, the extension's major opcode `xfixes`.
    case xfixesQueryVersion(xfixes: UInt8, major: UInt32, minor: UInt32)
    /// XFIXES `SelectSelectionInput`.
    case xfixesSelectSelectionInput(xfixes: UInt8, window: X11Window, selection: X11Atom, eventMask: UInt32)
    /// BIG-REQUESTS `BigReqEnable`.
    case bigRequestsEnable(bigRequests: UInt8)
}

/// One packet the server sent, framed by ``X11Wire/packetLength(header:)``.
public enum X11Packet: Hashable, Sendable {
    /// A reply, header included, decoded by whoever knows the request it answers.
    case reply(sequence: UInt16, Data)
    case error(X11Error)
    case event(sequence: UInt16, X11Event)
}

/// An error packet.
public struct X11Error: Hashable, Sendable {
    public let code: UInt8
    public let sequence: UInt16
    /// The bad resource, atom or value, as the code says.
    public let value: UInt32
    public let minorOpcode: UInt16
    public let majorOpcode: UInt8

    public init(code: UInt8, sequence: UInt16, value: UInt32, minorOpcode: UInt16, majorOpcode: UInt8) {
        self.code = code
        self.sequence = sequence
        self.value = value
        self.minorOpcode = minorOpcode
        self.majorOpcode = majorOpcode
    }
}

/// The events this client reads; every other is `other`.
public enum X11Event: Hashable, Sendable {
    case propertyNotify(window: X11Window, atom: X11Atom, time: UInt32, deleted: Bool)
    case selectionClear(time: UInt32, owner: X11Window, selection: X11Atom)
    case selectionRequest(X11SelectionRequest)
    case selectionNotify(time: UInt32, requestor: X11Window, selection: X11Atom, target: X11Atom, property: X11Atom)
    case destroyNotify(window: X11Window)
    /// XFIXES `SelectionNotify`: `selection`'s owner is now `owner`, at `timestamp`.
    case ownerChanged(owner: X11Window, selection: X11Atom, timestamp: UInt32)
    case other(code: UInt8)
}

/// A `SelectionRequest`: `requestor` asks `owner` to convert `selection` to `target` into `property`.
public struct X11SelectionRequest: Hashable, Sendable {
    public let time: UInt32
    public let owner: X11Window
    public let requestor: X11Window
    public let selection: X11Atom
    public let target: X11Atom
    /// None from a client older than ICCCM's conventions, which asks for `target` as the property.
    public let property: X11Atom

    public init(
        time: UInt32, owner: X11Window, requestor: X11Window, selection: X11Atom, target: X11Atom, property: X11Atom
    ) {
        self.time = time
        self.owner = owner
        self.requestor = requestor
        self.selection = selection
        self.target = target
        self.property = property
    }
}

/// A `GetProperty` reply.
public struct X11PropertyValue: Hashable, Sendable {
    /// None when the property does not exist.
    public let type: X11Atom
    public let format: UInt8
    /// What the read left unread, in bytes.
    public let bytesAfter: UInt32
    public let value: Data
}

/// What the server answered the connection setup with.
public enum X11SetupReply: Hashable, Sendable {
    case refused(reason: String)
    case authenticate(reason: String)
    case accepted(root: X11Window, resourceBase: UInt32, resourceMask: UInt32)
}

/// The X11 protocol's encoding, LSB first, of what this client sends and reads.
public enum X11Wire {
    /// `bytes` as the opening of a connection: protocol 11.0, LSB first, authorized by `name` and `data`.
    public static func setupRequest(authorizationName name: Data, data: Data) -> Data {
        var writer = Writer()
        writer.u8(0x6C)
        writer.u8(0)
        writer.u16(11)
        writer.u16(0)
        writer.u16(UInt16(truncatingIfNeeded: name.count))
        writer.u16(UInt16(truncatingIfNeeded: data.count))
        writer.u16(0)
        writer.padded(name)
        writer.padded(data)
        return writer.bytes
    }

    /// The setup reply whose first 8 bytes are `header` and whose additional data is `body`; nil when malformed.
    public static func setupReply(header: Data, body: Data) -> X11SetupReply? {
        let header = Reader(header)
        let body = Reader(body)
        guard header.count >= 8 else { return nil }
        switch header.u8(0) {
        case 0:
            return .refused(reason: body.string(at: 0, count: Int(header.u8(1))) ?? "")
        case 2:
            return .authenticate(reason: body.string(at: 0, count: body.count) ?? "")
        case 1:
            guard body.count >= 32 else { return nil }
            let vendor = Int(body.u16(16))
            let formats = Int(body.u8(21))
            let screens = 32 + vendor + padding(vendor) + 8 * formats
            guard body.u8(20) > 0, body.count >= screens + 4 else { return nil }
            return .accepted(
                root: X11Window(body.u32(screens)), resourceBase: body.u32(4), resourceMask: body.u32(8))
        default:
            return nil
        }
    }

    /// The bytes of `request`, with the BIG-REQUESTS extended length when it is longer than the core length field
    /// can say.
    public static func encode(_ request: X11Request) -> Data {
        var writer = Writer()
        switch request {
        case .createWindow(let window, let parent, let eventMask):
            writer.header(1, 0)
            writer.u32(window.rawValue)
            writer.u32(parent.rawValue)
            writer.u16(UInt16(bitPattern: -1))
            writer.u16(UInt16(bitPattern: -1))
            writer.u16(1)
            writer.u16(1)
            writer.u16(0)
            writer.u16(2)  // InputOnly
            writer.u32(0)  // CopyFromParent
            writer.u32(0x800)  // event-mask
            writer.u32(eventMask)
        case .selectInput(let window, let eventMask):
            writer.header(2, 0)
            writer.u32(window.rawValue)
            writer.u32(0x800)  // event-mask
            writer.u32(eventMask)
        case .destroyWindow(let window):
            writer.header(4, 0)
            writer.u32(window.rawValue)
        case .internAtom(let name):
            writer.header(16, 0)
            writer.u16(UInt16(truncatingIfNeeded: name.utf8.count))
            writer.u16(0)
            writer.padded(Data(name.utf8))
        case .changeProperty(let window, let property, let type, let format, let append, let data):
            writer.header(18, append ? 2 : 0)
            writer.u32(window.rawValue)
            writer.u32(property.rawValue)
            writer.u32(type.rawValue)
            writer.u8(format)
            writer.zeros(3)
            writer.u32(UInt32(truncatingIfNeeded: data.count / max(Int(format) / 8, 1)))
            writer.padded(data)
        case .deleteProperty(let window, let property):
            writer.header(19, 0)
            writer.u32(window.rawValue)
            writer.u32(property.rawValue)
        case .getProperty(let window, let property, let delete, let longLength):
            writer.header(20, delete ? 1 : 0)
            writer.u32(window.rawValue)
            writer.u32(property.rawValue)
            writer.u32(0)
            writer.u32(0)
            writer.u32(longLength)
        case .setSelectionOwner(let owner, let selection, let time):
            writer.header(22, 0)
            writer.u32(owner.rawValue)
            writer.u32(selection.rawValue)
            writer.u32(time)
        case .getSelectionOwner(let selection):
            writer.header(23, 0)
            writer.u32(selection.rawValue)
        case .convertSelection(let requestor, let selection, let target, let property, let time):
            writer.header(24, 0)
            writer.u32(requestor.rawValue)
            writer.u32(selection.rawValue)
            writer.u32(target.rawValue)
            writer.u32(property.rawValue)
            writer.u32(time)
        case .sendSelectionNotify(let requestor, let time, let selection, let target, let property):
            writer.header(25, 0)
            writer.u32(requestor.rawValue)
            writer.u32(0)
            writer.u8(31)
            writer.zeros(3)
            writer.u32(time)
            writer.u32(requestor.rawValue)
            writer.u32(selection.rawValue)
            writer.u32(target.rawValue)
            writer.u32(property.rawValue)
            writer.zeros(8)
        case .queryExtension(let name):
            writer.header(98, 0)
            writer.u16(UInt16(truncatingIfNeeded: name.utf8.count))
            writer.u16(0)
            writer.padded(Data(name.utf8))
        case .xfixesQueryVersion(let xfixes, let major, let minor):
            writer.header(xfixes, 0)
            writer.u32(major)
            writer.u32(minor)
        case .xfixesSelectSelectionInput(let xfixes, let window, let selection, let eventMask):
            writer.header(xfixes, 2)
            writer.u32(window.rawValue)
            writer.u32(selection.rawValue)
            writer.u32(eventMask)
        case .bigRequestsEnable(let bigRequests):
            writer.header(bigRequests, 0)
        }
        return writer.request()
    }

    /// How many bytes the packet `header` opens takes, from its first 8 bytes: a reply's 32 and its additional
    /// data, and every other packet's 32.
    public static func packetLength(header: Data) -> Int {
        let header = Reader(header)
        guard header.u8(0) == 1 else { return 32 }
        return 32 + 4 * Int(header.u32(4))
    }

    /// The packet `bytes` hold, whole, an XFIXES event numbered from `xfixesFirstEvent`.
    public static func packet(_ bytes: Data, xfixesFirstEvent: UInt8) -> X11Packet {
        let packet = Reader(bytes)
        let sequence = packet.u16(2)
        switch packet.u8(0) {
        case 0:
            return .error(
                X11Error(
                    code: packet.u8(1), sequence: sequence, value: packet.u32(4), minorOpcode: packet.u16(8),
                    majorOpcode: packet.u8(10)))
        case 1:
            return .reply(sequence: sequence, bytes)
        default:
            return .event(sequence: sequence, event(packet, xfixesFirstEvent: xfixesFirstEvent))
        }
    }

    private static func event(_ packet: Reader, xfixesFirstEvent: UInt8) -> X11Event {
        let code = packet.u8(0) & 0x7F
        switch code {
        case 17:
            return .destroyNotify(window: X11Window(packet.u32(8)))
        case 28:
            return .propertyNotify(
                window: X11Window(packet.u32(4)), atom: X11Atom(packet.u32(8)), time: packet.u32(12),
                deleted: packet.u8(16) == 1)
        case 29:
            return .selectionClear(
                time: packet.u32(4), owner: X11Window(packet.u32(8)), selection: X11Atom(packet.u32(12)))
        case 30:
            return .selectionRequest(
                X11SelectionRequest(
                    time: packet.u32(4), owner: X11Window(packet.u32(8)), requestor: X11Window(packet.u32(12)),
                    selection: X11Atom(packet.u32(16)), target: X11Atom(packet.u32(20)),
                    property: X11Atom(packet.u32(24))))
        case 31:
            return .selectionNotify(
                time: packet.u32(4), requestor: X11Window(packet.u32(8)), selection: X11Atom(packet.u32(12)),
                target: X11Atom(packet.u32(16)), property: X11Atom(packet.u32(20)))
        case xfixesFirstEvent:
            return .ownerChanged(
                owner: X11Window(packet.u32(8)), selection: X11Atom(packet.u32(12)), timestamp: packet.u32(16))
        default:
            return .other(code: code)
        }
    }

    /// The owner a `GetSelectionOwner` reply names.
    public static func selectionOwner(_ reply: Data) -> X11Window? {
        let reply = Reader(reply)
        return reply.count >= 32 ? X11Window(reply.u32(8)) : nil
    }

    /// The property a `GetProperty` reply carries.
    public static func property(_ reply: Data) -> X11PropertyValue? {
        let reply = Reader(reply)
        guard reply.count >= 32 else { return nil }
        let format = reply.u8(1)
        let length = Int(reply.u32(16)) * Int(format / 8)
        guard reply.count >= 32 + length else { return nil }
        return X11PropertyValue(
            type: X11Atom(reply.u32(8)), format: format, bytesAfter: reply.u32(12),
            value: reply.data.subdata(in: reply.data.startIndex + 32..<reply.data.startIndex + 32 + length))
    }

    /// The atom an `InternAtom` reply names.
    public static func internedAtom(_ reply: Data) -> X11Atom? {
        let reply = Reader(reply)
        return reply.count >= 32 ? X11Atom(reply.u32(8)) : nil
    }

    /// A `QueryExtension` reply's major opcode and first event; nil when the extension is absent.
    public static func extensionPresent(_ reply: Data) -> (opcode: UInt8, firstEvent: UInt8)? {
        let reply = Reader(reply)
        guard reply.count >= 32, reply.u8(8) == 1 else { return nil }
        return (reply.u8(9), reply.u8(10))
    }

    /// The major version an XFIXES `QueryVersion` reply names.
    public static func xfixesMajorVersion(_ reply: Data) -> UInt32? {
        let reply = Reader(reply)
        return reply.count >= 32 ? reply.u32(8) : nil
    }

    /// The longest request, in bytes, a `BigReqEnable` reply allows.
    public static func bigRequestsMaximum(_ reply: Data) -> Int? {
        let reply = Reader(reply)
        return reply.count >= 32 ? 4 * Int(reply.u32(8)) : nil
    }

    /// The padding that brings `count` bytes to a multiple of 4.
    static func padding(_ count: Int) -> Int {
        (4 - count % 4) % 4
    }

    /// Little-endian fields read at fixed offsets; a field past the end reads as zero.
    private struct Reader {
        let data: Data

        init(_ data: Data) {
            self.data = data
        }

        var count: Int { data.count }

        func u8(_ offset: Int) -> UInt8 {
            offset < data.count ? data[data.startIndex + offset] : 0
        }

        func u16(_ offset: Int) -> UInt16 {
            UInt16(u8(offset)) | UInt16(u8(offset + 1)) << 8
        }

        func u32(_ offset: Int) -> UInt32 {
            UInt32(u16(offset)) | UInt32(u16(offset + 2)) << 16
        }

        func string(at offset: Int, count: Int) -> String? {
            guard offset + count <= data.count else { return nil }
            return String(decoding: data[data.startIndex + offset..<data.startIndex + offset + count], as: UTF8.self)
        }
    }

    /// A request's bytes, its length field filled in by ``request()``.
    private struct Writer {
        var bytes = Data()

        mutating func header(_ opcode: UInt8, _ data: UInt8) {
            u8(opcode)
            u8(data)
            u16(0)
        }

        mutating func u8(_ value: UInt8) {
            bytes.append(value)
        }

        mutating func u16(_ value: UInt16) {
            bytes.append(UInt8(truncatingIfNeeded: value))
            bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        }

        mutating func u32(_ value: UInt32) {
            u16(UInt16(truncatingIfNeeded: value))
            u16(UInt16(truncatingIfNeeded: value >> 16))
        }

        mutating func zeros(_ count: Int) {
            bytes.append(contentsOf: repeatElement(0, count: count))
        }

        mutating func padded(_ data: Data) {
            bytes.append(data)
            zeros(X11Wire.padding(data.count))
        }

        /// The request whose header ``header(_:_:)`` began, its length in 4-byte units in the core field, or, past
        /// what that holds, the core field 0 and the length, which then counts the 4 bytes it takes, after it.
        func request() -> Data {
            var request = bytes
            let units = request.count / 4
            if units <= Int(UInt16.max) {
                request[request.startIndex + 2] = UInt8(truncatingIfNeeded: units)
                request[request.startIndex + 3] = UInt8(truncatingIfNeeded: units >> 8)
                return request
            }
            var extended = Writer()
            extended.u32(UInt32(truncatingIfNeeded: units + 1))
            request.insert(contentsOf: extended.bytes, at: request.startIndex + 4)
            return request
        }
    }
}
#endif
