/// The Mac screen a stream is shown on.
public struct ScreenFacts: Equatable, Sendable {
    /// Native pixels of the panel.
    public var pixelWidth: Int
    public var pixelHeight: Int
    /// Backing scale: 1, or 2 on a Retina screen.
    public var scale: Double
    public var maxFPS: Int

    public init(pixelWidth: Int, pixelHeight: Int, scale: Double, maxFPS: Int) {
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.scale = scale
        self.maxFPS = maxFPS
    }
}

/// The picture a stream asks for, from the configuration and this Mac's screen: what Moonlight requests and what a
/// virtual display on the host is set to.
public struct StreamDisplayProfile: Equatable, Sendable {
    public var mode: StreamMode
    public var scale: HostScale

    /// Without a screen, `auto` means 1920x1080, as in `diarchy-stream`. A fixed resolution is kept exactly; only
    /// the frame rate is capped to what the screen can show.
    public init(config: DiarchyConfig, screen: ScreenFacts?) {
        var width = 1920
        var height = 1080
        let parts = config.streamResolution.split(separator: "x").compactMap { Int($0) }
        if parts.count == 2 {
            (width, height) = (parts[0], parts[1])
        } else if let screen {
            (width, height) = (screen.pixelWidth & ~1, screen.pixelHeight & ~1)
        }
        var fps = config.streamFPS
        if let screen, screen.maxFPS > 0 { fps = min(fps, screen.maxFPS) }
        mode = StreamMode(width: width, height: height, fps: fps)

        let retinaScales: [HostScale] = [.x160, .x200, .x150, .x125]
        let isRetina = (screen?.scale ?? 1) > 1
        scale = (isRetina ? retinaScales.first { $0.divides(width) && $0.divides(height) } : nil) ?? .x1
    }
}

extension StreamCodec {
    /// The codec to stream with: a chosen one stays; `auto` is AV1 only when this Mac decodes it in hardware and
    /// the host can encode it, else HEVC.
    public func decided(hostCodecs: [String], decodesAV1: Bool) -> StreamCodec {
        guard self == .auto else { return self }
        return decodesAV1 && hostCodecs.contains("av1") ? .av1 : .hevc
    }
}
