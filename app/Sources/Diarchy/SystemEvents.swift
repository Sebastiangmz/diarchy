import AppKit
import Network

/// Sleep, wake and network changes of this Mac, in the order they happen.
enum SystemEvent: Sendable {
    case willSleep
    case didWake
    /// Describes the current network path; it is reported at launch and whenever the system sees it change.
    case networkPath(String)
}

/// Keeps the observers alive for as long as the events are wanted.
@MainActor
final class SystemEvents {
    let stream: AsyncStream<SystemEvent>
    private let pathMonitor = NWPathMonitor()
    private var observers: [any NSObjectProtocol] = []

    init() {
        let (stream, continuation) = AsyncStream.makeStream(of: SystemEvent.self)
        self.stream = stream
        let center = NSWorkspace.shared.notificationCenter
        for (name, event) in [
            (NSWorkspace.willSleepNotification, SystemEvent.willSleep),
            (NSWorkspace.didWakeNotification, SystemEvent.didWake),
        ] {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { _ in continuation.yield(event) })
        }
        pathMonitor.pathUpdateHandler = { path in
            // Another Wi-Fi network keeps the interface name, so the routers are part of the description.
            let interfaces = path.availableInterfaces.map(\.name)
            continuation.yield(.networkPath("\(path.status) \(interfaces) \(path.gateways)"))
        }
        pathMonitor.start(queue: DispatchQueue(label: "dev.sebastiangmz.diarchy.network-path"))
    }
}
