/// The menu's entry of one drag on its way: what it is, and below that where to and how far.
public struct TransferPresentation: Equatable, Sendable, Identifiable {
    public var id: UInt32
    public var title: String
    public var detail: String
    /// The files are leaving this Mac.
    public var toHost: Bool
    /// What VoiceOver calls the entry's Stop button.
    public var stopLabel: String

    public init(_ transfer: FilesStatus.Transfer) {
        id = transfer.id
        toHost = transfer.toHost
        title = transfer.items > 1 ? "\(transfer.name) and \(transfer.items - 1) more" : transfer.name
        let place = transfer.toHost ? "the host" : "this Mac"
        detail = "To \(place), \(Self.progress(done: transfer.done, total: transfer.total))"
        stopLabel = "Stop sending \(title) to \(place)"
    }

    private static func progress(done: UInt64, total: UInt64?) -> String {
        guard let total else { return "counting…" }
        // Rounded down, so that only a complete transfer says 100.
        return "\(done >= total ? 100 : Int(Double(done) / Double(total) * 100)) %"
    }
}
