/// The two programs on the Host, as arguments for a process on the Mac.
public struct HostCommands: Sendable {
    /// The path of the program on this Mac, then its arguments: `diarchy-ssh --own -- diarchy-windows control`.
    public var control: [String]
    public var media: [String]

    public init(control: [String], media: [String]) {
        self.control = control
        self.media = media
    }
}
