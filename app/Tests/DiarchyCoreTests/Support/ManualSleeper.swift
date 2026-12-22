import Foundation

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

    /// Sleeps of other lengths that `nap(of:)` passed over.
    private let lock = NSLock()
    private nonisolated(unsafe) var skipped: [(Duration, OneShot)] = []  // `lock` guards it

    /// The first sleep of this length not handed out yet, still parked.
    func nap(of duration: Duration) async -> OneShot? {
        let earlier = lock.withLock {
            skipped.firstIndex { $0.0 == duration }.map { skipped.remove(at: $0).1 }
        }
        if let earlier { return earlier }
        for await (asked, wake) in naps {
            if asked == duration { return wake }
            lock.withLock { skipped.append((asked, wake)) }
        }
        return nil
    }

    /// The next sleep that starts, still parked.
    func nextNap() async -> (Duration, OneShot)? {
        for await nap in naps { return nap }
        return nil
    }
}
