import KernovaClipboardItems

extension ClipboardLocalOffer {
    /// What ``serve(item:representation:byteCeiling:)`` serves to a pull that takes any size, under the backstop, its
    /// access let go: a serve waits on whatever the representation comes from — a promise's call-in, an upstream pull —
    /// and none of those sets a deadline of its own.
    public func served(
        item: Int, representation: Int, fileID: String = #fileID, line: Int = #line
    ) async throws -> ClipboardServedRepresentation {
        try await Backstop("ClipboardLocalOffer.serve(item:representation:byteCeiling:)", fileID: fileID, line: line)
            .run {
                try await self.serve(item: item, representation: representation, byteCeiling: .max).representation
            }
    }
}
