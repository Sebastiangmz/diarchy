/// Sleep, wake and network changes of this Mac, in the order they happen.
public enum SystemEvent: Sendable {
    case willSleep
    case didWake
    /// Describes the current network path; it is reported at launch and whenever the system sees it change.
    case networkPath(String)

    /// Hands the event to whoever acts on it. On a wake the monitor has the repair scheduled before the controller
    /// hears of it, so a stream restart that waits for the repair cannot miss it.
    public func deliver(to controller: ModeController, monitor: ConnectionMonitor) async {
        switch self {
        case .willSleep: await controller.systemWillSleep()
        case .didWake:
            await monitor.didWake()
            await controller.systemDidWake()
        case .networkPath(let path): await monitor.networkPathChanged(path)
        }
    }
}
