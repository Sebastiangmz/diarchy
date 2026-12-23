import CoreGraphics
import DiarchyWindowsCore
import Foundation
import Testing

/// Entries as `CGWindowListCopyWindowInfo` returns them on macOS 27, recorded and stripped of names and titles.
private func entry(
    _ number: Int, pid: Int, layer: Int = 0, alpha: Double = 1, bounds: CGRect = CGRect(x: 0, y: 33, width: 1470, height: 923),
    owner: String = "App", title: String? = "Untitled", sharing: Int = 1
) -> [String: Any] {
    var entry: [String: Any] = [
        "kCGWindowNumber": number, "kCGWindowOwnerPID": pid, "kCGWindowLayer": layer, "kCGWindowAlpha": alpha,
        "kCGWindowBounds": bounds.dictionaryRepresentation, "kCGWindowOwnerName": owner, "kCGWindowStoreType": 1,
        "kCGWindowSharingState": sharing, "kCGWindowIsOnscreen": true,
    ]
    entry["kCGWindowName"] = title
    return entry
}

private let owners: [pid_t: WindowOwner] = [
    10: WindowOwner(bundleID: "com.apple.Terminal", policy: .regular),
    11: WindowOwner(bundleID: "com.example.editor", policy: .regular),
    20: WindowOwner(bundleID: "com.apple.dock", policy: .accessory),
    21: WindowOwner(bundleID: "com.example.notch", policy: .accessory),
    22: WindowOwner(bundleID: "com.example.menutool", policy: .accessory),
    23: WindowOwner(bundleID: "com.example.tiler", policy: .regular),
    24: WindowOwner(bundleID: "com.example.overlay", policy: .background),
    30: WindowOwner(bundleID: "dev.sebastiangmz.diarchy.windows", policy: .regular),
    31: WindowOwner(bundleID: "dev.sebastiangmz.diarchy-file-portal", policy: .accessory),
    40: WindowOwner(bundleID: "com.apple.finder", policy: .regular),
]

@MainActor private let recorded: [[String: Any]] = [
    entry(1, pid: 99, layer: 2147483630, bounds: CGRect(x: 503, y: 468, width: 28, height: 40), owner: "Window Server"),
    entry(2, pid: 21, layer: 25, bounds: CGRect(x: 645, y: 0, width: 179, height: 33)),
    entry(3, pid: 99, layer: 24, bounds: CGRect(x: 0, y: 0, width: 1470, height: 33), owner: "Window Server"),
    entry(4, pid: 23, layer: 3, title: nil, sharing: 0),
    entry(5, pid: 23, title: nil, sharing: 0),
    entry(6, pid: 11, bounds: CGRect(x: 10, y: 40, width: 1200, height: 800)),
    entry(7, pid: 11, alpha: 0),
    entry(8, pid: 11, bounds: CGRect(x: 735, y: 477, width: 1, height: 1)),
    entry(9, pid: 11, bounds: CGRect(x: 0, y: 388, width: 400, height: 30)),
    entry(10, pid: 24, bounds: CGRect(x: 0, y: 0, width: 1470, height: 956), title: nil),
    entry(11, pid: 22, title: nil),
    entry(12, pid: 22, bounds: CGRect(x: 200, y: 200, width: 500, height: 400), title: "Settings"),
    entry(13, pid: 30),
    entry(14, pid: 31, layer: 0, bounds: CGRect(x: 0, y: 0, width: 300, height: 300)),
    entry(15, pid: 10, owner: "Terminal", title: nil),
    entry(16, pid: 20, layer: 20, bounds: CGRect(x: 0, y: 900, width: 1470, height: 56)),
    entry(17, pid: 40, layer: -2147483603, bounds: CGRect(x: 0, y: 0, width: 1470, height: 956), title: nil),
    entry(18, pid: 12345),
]

@MainActor
struct MacWindowRulesTests {
    private func listed(_ entries: [[String: Any]]? = nil, ownPID: pid_t = 1, canRecord: Bool = true) -> [MacWindow] {
        MacWindowRules.windows((entries ?? recorded).compactMap(WindowRecord.init), ownPID: ownPID, canRecord: canRecord) {
            owners[$0]
        }
    }

    @Test func onlyRealWindowsAreListedFrontToBack() {
        #expect(listed().map(\.id) == [6, 12, 15])
    }

    @Test func ownProcessIsLeftOut() {
        #expect(listed(ownPID: 11).map(\.id) == [12, 15])
    }

    /// As recorded on macOS 27: without the Screen Recording permission no window has a title and all are protected.
    @Test func withoutThePermissionTheWindowsOfOrdinaryApplicationsAreListed() {
        let hidden = recorded.map { entry in
            entry.merging(["kCGWindowSharingState": 0]) { $1 }.filter { $0.key != "kCGWindowName" }
        }
        let ids = listed(hidden, canRecord: false).map(\.id)
        #expect(ids.contains(6) && ids.contains(15))
        #expect(!ids.contains(7) && !ids.contains(12) && !ids.contains(13))
    }

    @Test func theEntryBecomesAWindow() throws {
        let window = try #require(listed().first { $0.id == 15 })
        #expect(window.app == "Terminal")
        #expect(window.bundleID == "com.apple.Terminal")
        #expect(window.title == "")
        #expect(window.terminal)
        #expect(!window.sent)
        #expect(window.frame == CGRect(x: 0, y: 33, width: 1470, height: 923))
        #expect(listed().first?.terminal == false)
    }

    /// macOS ties a menu to a panel, but not to an ordinary window, so it is found by its place.
    @Test func theMenusOfAWindowAreThoseOfItsApplicationThatLieOnIt() {
        let window = CGRect(x: 100, y: 100, width: 800, height: 600)
        let on = CGRect(x: 60, y: 300, width: 200, height: 150), beside = CGRect(x: 950, y: 300, width: 200, height: 150)
        let records = [
            entry(1, pid: 11, layer: 101, bounds: on), entry(2, pid: 11, layer: 101, bounds: beside),
            entry(3, pid: 12, layer: 101, bounds: on), entry(4, pid: 11, layer: 101, alpha: 0, bounds: on),
            entry(5, pid: 11, bounds: on),
        ].compactMap(WindowRecord.init)
        #expect(MacWindowRules.menus(records, of: 11, on: window).map(\.id) == [1])
    }
}
