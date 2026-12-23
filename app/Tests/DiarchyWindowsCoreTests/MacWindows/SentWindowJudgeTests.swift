import DiarchyWindowsCore
import Testing

private func presence(onscreen: Bool = false, listed: Bool? = false, minimized: Bool = false, locked: Bool = false)
    -> WindowPresence
{
    WindowPresence(onscreen: onscreen, listedByApplication: listed, minimized: minimized, screenLocked: locked)
}

struct SentWindowJudgeTests {
    @Test func aWindowTakenOffTheScreenByItsApplicationIsClosed() {
        var judge = SentWindowJudge()
        #expect(judge.verdict(presence(onscreen: true), now: 1) == nil)
        #expect(judge.verdict(presence(), now: 1.1) == nil, "not at once")
        #expect(judge.verdict(presence(), now: 1.7) == .closed)
    }

    @Test func aMinimisedWindowEnds() {
        var judge = SentWindowJudge()
        #expect(judge.verdict(presence(listed: true, minimized: true), now: 1) == .minimized)
    }

    @Test(arguments: [presence(listed: true), presence(listed: nil), presence(locked: true)])
    func aWindowThatIsOnlyHiddenStays(hidden: WindowPresence) {
        var judge = SentWindowJudge()
        _ = judge.verdict(presence(onscreen: true), now: 1)
        #expect(judge.verdict(hidden, now: 1.1) == nil)
        #expect(judge.verdict(hidden, now: 60) == nil)
    }

    /// The list of an application holds only the windows of the current Space.
    @Test(arguments: [0.9, 1.2])
    func aWindowOnAnotherSpaceStays(spaceChange: Double) {
        var judge = SentWindowJudge()
        _ = judge.verdict(presence(onscreen: true), now: 1)
        judge.spaceChanged(now: spaceChange)
        #expect(judge.verdict(presence(), now: 1.1) == nil)
        #expect(judge.verdict(presence(), now: 60) == nil)
    }

    @Test func afterTheUserIsBackTheRuleHoldsAgain() {
        var judge = SentWindowJudge()
        judge.spaceChanged(now: 1)
        _ = judge.verdict(presence(onscreen: true), now: 5)
        #expect(judge.verdict(presence(), now: 5.1) == nil)
        #expect(judge.verdict(presence(), now: 6) == .closed)
    }
}
