import DiarchyCore
import Foundation
import Testing

struct ControlPermissionTests {
    /// Apple renamed the page twice; a name that System Settings does not show sends people nowhere.
    @Test(arguments: [
        (OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0), "Accessibility"),
        (OperatingSystemVersion(majorVersion: 26, minorVersion: 6, patchVersion: 2), "Accessibility"),
        (OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 1), "Device Control and Data Access"),
        (OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0), "System & App Protection Override"),
        (OperatingSystemVersion(majorVersion: 28, minorVersion: 0, patchVersion: 0), "System & App Protection Override"),
    ])
    func thePageHasTheNameOfItsMacOS(version: OperatingSystemVersion, name: String) {
        #expect(ControlPermission(version: version).page == name)
    }

    /// Since 27.3 macOS asks nothing by itself, and with chosen applications only it refuses posted clicks and keys.
    @Test func sinceTheSplitTheStepsNameWhatToPress() {
        let new = ControlPermission(version: OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0))
        #expect(new.steps.contains("Recently Requested") && new.steps.contains("Bypass System Protections"))
        let old = ControlPermission(version: OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0))
        #expect(!old.steps.contains("Bypass"))
    }
}
