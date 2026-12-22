@testable import DiarchyCore

/// Every injected sleep parks until the test ends it, so no test waits on a clock.
final class ManualSleeper: Sendable {
    /// Each sleep that started: how long it asked for, and what ends it.
    let naps: AsyncStream<(Duration, OneShot)>
    private let continuation: AsyncStream<(Duration, OneShot)>.Continuation

    init() { (naps, continuation) = AsyncStream.makeStream(of: (Duration, OneShot).self) }

    func sleep(_ duration: Duration) async {
        let wake = OneShot()
        continuation.yield((duration, wake))
        await wake.wait()
    }

    /// The next sleep that starts, still parked.
    func nextNap() async -> (Duration, OneShot)? {
        for await nap in naps { return nap }
        return nil
    }
}
