import Foundation
import KernovaPasteboard

/// A file promise whose source a test plays: it names its files, each of one
/// type, once called in, as a Photos asset does, and writes each into the
/// destination it is called in to when the test delivers it.
@MainActor
public final class FakeFilePromiseReceiver: FilePromiseReceiving {
    private let files: [(name: String, data: Data)]
    private var calledIn: (destination: URL, reader: (URL, (any Error)?) -> Void)?

    /// Its files' names, once called in.
    public private(set) var fileNames: [String] = []
    /// Its files' type, declared up front.
    public let fileTypes: [String]

    /// How many times it has been called in.
    public private(set) var callIns = 0

    /// A promise of `files`, each a regular file of its bytes, of type `fileType`.
    public init(files: [(name: String, data: Data)], fileType: String) {
        self.files = files
        self.fileTypes = [fileType]
    }

    /// Names its files and keeps `destination` and `reader` for ``deliver(_:)``, writing nothing yet.
    public func receivePromisedFiles(
        atDestination destination: URL, options: [AnyHashable: Any], operationQueue: OperationQueue,
        reader: @escaping (URL, (any Error)?) -> Void
    ) {
        callIns += 1
        fileNames = files.map(\.name)
        calledIn = (destination, reader)
    }

    /// Writes file `index` where it was called in to, and reports it.
    public func deliver(_ index: Int) {
        guard let (destination, reader) = calledIn else { preconditionFailure("delivered before a call-in") }
        let (name, data) = files[index]
        let url = destination.appendingPathComponent(name)
        do {
            try data.write(to: url)
            reader(url, nil)
        } catch {
            reader(url, error)
        }
    }
}
