import Testing

@testable import DiarchyCore

private func config(resolution: String = "auto", fps: Int = 60) -> DiarchyConfig {
    var config = DiarchyConfig(sshUser: "user", lanHost: "host.example")
    config.streamResolution = resolution
    config.streamFPS = fps
    return config
}

private func screen(_ width: Int, _ height: Int, scale: Double = 2, maxFPS: Int = 120) -> ScreenFacts {
    ScreenFacts(pixelWidth: width, pixelHeight: height, scale: scale, maxFPS: maxFPS)
}

@Suite struct StreamDisplayProfileTests {
    @Test(arguments: [
        // Native Retina panels: the first of 1.6, 2, 1.5, 1.25 that leaves whole sizes.
        (2560, 1600, HostScale.x160), (2880, 1864, .x160), (3024, 1964, .x200), (3456, 2234, .x200),
    ])
    func automaticResolutionOnRetinaIsTheNativeSizeWithAWholeScale(width: Int, height: Int, scale: HostScale) {
        let profile = StreamDisplayProfile(config: config(), screen: screen(width, height))
        #expect(profile.mode == StreamMode(width: width, height: height, fps: 60))
        #expect(profile.scale == scale)
    }

    @Test func aOneTimesScreenIsNotScaled() {
        let profile = StreamDisplayProfile(config: config(), screen: screen(2560, 1440, scale: 1))
        #expect(profile.mode.resolution == "2560x1440")
        #expect(profile.scale == .x1)
    }

    @Test(arguments: [
        (1503, 903, HostScale.x150),  // 1.6 and 2 leave fractions; 1.5 does not
        (1505, 905, .x125),
        (1250, 1000, .x200),
        (1001, 701, .x1),  // nothing fits
    ])
    func theScaleIsTheFirstWithWholeResults(width: Int, height: Int, scale: HostScale) {
        let profile = StreamDisplayProfile(
            config: config(resolution: "\(width)x\(height)"), screen: screen(3024, 1964))
        #expect(profile.scale == scale)
    }

    @Test func oddNativeSizesBecomeEven() {
        let profile = StreamDisplayProfile(config: config(), screen: screen(3455, 2235, scale: 1))
        #expect(profile.mode.resolution == "3454x2234")
    }

    @Test(arguments: [(120, 60, 60), (60, 120, 60), (240, 120, 120), (60, 0, 60)])
    func theFrameRateNeverExceedsTheScreen(configured: Int, screenMax: Int, expected: Int) {
        let profile = StreamDisplayProfile(
            config: config(fps: configured), screen: screen(2560, 1600, maxFPS: screenMax))
        #expect(profile.mode.fps == expected)
    }

    @Test func aFixedResolutionIsKeptExactly() {
        let profile = StreamDisplayProfile(config: config(resolution: "1365x767"), screen: screen(3024, 1964))
        #expect(profile.mode.resolution == "1365x767")
    }

    @Test func withoutAScreenAutomaticMeansFullHDAtTheConfiguredRate() {
        let profile = StreamDisplayProfile(config: config(fps: 90), screen: nil)
        #expect(profile.mode == StreamMode(width: 1920, height: 1080, fps: 90))
        #expect(profile.scale == .x1)
    }

    @Test(arguments: [
        (StreamCodec.auto, ["h264", "hevc", "av1"], true, StreamCodec.av1),
        (.auto, ["h264", "hevc", "av1"], false, .hevc),
        (.auto, ["h264", "hevc"], true, .hevc),
        (.h264, ["h264", "hevc", "av1"], true, .h264),
        (.av1, ["h264"], false, .av1),
    ])
    func theAutomaticCodecNeedsBothSidesForAV1(
        chosen: StreamCodec, hostCodecs: [String], decodesAV1: Bool, expected: StreamCodec
    ) {
        #expect(chosen.decided(hostCodecs: hostCodecs, decodesAV1: decodesAV1) == expected)
    }
}
