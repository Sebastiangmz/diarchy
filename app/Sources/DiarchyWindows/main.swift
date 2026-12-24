import AppKit
import DiarchyCore
import DiarchyWindowsCore

/// Quitting gives every window back first.
@MainActor
final class HelperDelegate: NSObject, NSApplicationDelegate {
    private let helper: Helper

    init(helper: Helper) { self.helper = helper }

    func applicationDidFinishLaunching(_ notification: Notification) { helper.start() }

    /// Command-Q means the Host's windows, not the feature: they go back and the helper stays for the next one.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Only the end of the macOS session gives a reason, and it must not be refused.
        let reason = NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: kAEQuitReason)
        guard reason != nil else {
            Task { await helper.giveBackHostWindows() }
            return .terminateCancel
        }
        Task {
            await helper.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

signal(SIGPIPE, SIG_IGN)
// Before the helper: its menu and windows need it.
let application = NSApplication.shared
application.setActivationPolicy(.accessory)
let helper: Helper
if let words = ProcessInfo.processInfo.environment["DIARCHY_WINDOWS_HOST"]?.split(separator: " ").map(String.init) {
    // Tests: the words before `control`, `media` and `files` that reach an isolated session on the Host.
    helper = Helper(commands: HostCommands(control: words + ["control"], media: words + ["media"]), files: words + ["files"])
} else {
    let ssh = Paths.live().localBin("diarchy-ssh"), agent = "~/.local/bin/diarchy-windows"
    // Each channel has a connection of its own. Diarchy resets the shared one after a wake and when the network changes,
    // which would send every window home, and a large file on it would hold the pictures and the clipboard back.
    let own = [ssh, "--own", "--"]
    helper = Helper(
        commands: HostCommands(control: own + [agent, "control"], media: own + [agent, "media"]),
        files: own + ["~/.local/bin/diarchy-files", "channel"])
}
let delegate = HelperDelegate(helper: helper)
application.delegate = delegate
application.run()
