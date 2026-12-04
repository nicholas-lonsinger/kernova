import Foundation

/// What a file operation's error says, read from it and the errors under it
/// rather than from its own description, which names whichever path
/// Foundation picks.
enum FileErrorChain {
    /// `error` and every error under it, outermost first.
    static func errors(in error: any Error) -> [NSError] {
        var chain: [NSError] = []
        var next: NSError? = error as NSError
        while let current = next {
            chain.append(current)
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return chain
    }

    /// The system's wording of the innermost POSIX code under `error`
    /// ("Permission denied"), `nil` when it carries none.
    static func posixReason(in error: any Error) -> String? {
        errors(in: error).last { $0.domain == NSPOSIXErrorDomain }
            .map { String(cString: strerror(Int32($0.code))) }
    }
}
