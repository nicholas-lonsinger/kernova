#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// An X authority file (`XAUTHORITY`): entries of a big-endian 16-bit family, then an address, a display number, an
/// authorization name and its data, each a big-endian 16-bit length and its bytes.
public enum Xauthority {
    private struct Entry {
        let family: UInt16
        /// The display number as decimal digits; empty for every display.
        let number: Data
        let name: Data
        let data: Data
    }

    /// The authorization this client presents to display `display` over its local socket, from the authority file
    /// `file`: the first `MIT-MAGIC-COOKIE-1` entry of the local or wildcard family whose number is empty or
    /// `display`'s; nil when none is.
    public static func cookie(forDisplay display: Int, in file: Data) -> (name: Data, data: Data)? {
        let number = Data(String(display).utf8)
        let entry = entries(file).first { entry in
            entry.name == magicCookie && (entry.family == local || entry.family == wild)
                && (entry.number.isEmpty || entry.number == number)
        }
        return entry.map { ($0.name, $0.data) }
    }

    /// Every whole entry `file` holds, in order; a truncated last entry is left out.
    private static func entries(_ file: Data) -> [Entry] {
        var entries: [Entry] = []
        var offset = file.startIndex
        func counted() -> Data? {
            guard file.endIndex - offset >= 2 else { return nil }
            let count = Int(file[offset]) << 8 | Int(file[offset + 1])
            guard file.endIndex - offset - 2 >= count else { return nil }
            defer { offset += 2 + count }
            return file.subdata(in: offset + 2..<offset + 2 + count)
        }
        while file.endIndex - offset >= 2 {
            let family = UInt16(file[offset]) << 8 | UInt16(file[offset + 1])
            offset += 2
            guard counted() != nil, let number = counted(), let name = counted(), let data = counted() else { break }
            entries.append(Entry(family: family, number: number, name: name, data: data))
        }
        return entries
    }

    private static let magicCookie = Data("MIT-MAGIC-COOKIE-1".utf8)
    /// `FamilyLocal`: this host, by its name.
    private static let local: UInt16 = 256
    /// `FamilyWild`: any host.
    private static let wild: UInt16 = 65535
}
#endif
