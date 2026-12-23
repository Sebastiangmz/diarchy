import Foundation
import Observation

/// The connection to the Host: the control channel, and beside it the media channel. It reconnects by itself.
@MainActor @Observable
public final class LiveHostSession: HostSession {
    public private(set) var windows: [HostWindow] = []
    public private(set) var pictures: [String: WindowPicture] = [:]

    public var state: HostSessionState {
        if isSuspended { return .suspended }
        if isGreeted && isListed && isMediaUp {
            return isStreaming ? .suspended : isLocked ? .locked : .ready
        }
        return (isGreeted ? mediaFailure : failure).map(HostSessionState.unavailable) ?? .connecting
    }

    public var media: any MediaChannel { channel }

    /// `suspend` or `stop` has ended the connection.
    private var isSuspended = false
    /// The control channel greeted.
    private var isGreeted = false
    /// The first list arrived: without it, `ready` would read as a Host without windows.
    private var isListed = false
    private var isMediaUp = false
    private var isLocked = false
    private var isStreaming = false
    /// Why the last attempt of each channel failed, until one succeeds.
    private var failure: String?
    private var mediaFailure: String?

    @ObservationIgnored private let commands: HostCommands
    @ObservationIgnored private let screens: @MainActor () -> [MacScreen]
    @ObservationIgnored private let timing: LinkTiming
    @ObservationIgnored private let channel = LiveMediaChannel()

    /// Connects and reconnects; `nil` while suspended or not started.
    @ObservationIgnored private var loop: Task<Void, Never>?
    /// The end of the loop that `suspend` cancelled.
    @ObservationIgnored private var teardown: Task<Void, Never>?
    @ObservationIgnored private var isStopped = false
    @ObservationIgnored private var control: ControlLink?
    @ObservationIgnored private var mediaLink: MediaLink?
    @ObservationIgnored private var controlNap: Task<Void, Never>?
    @ObservationIgnored private var mediaNap: Task<Void, Never>?
    @ObservationIgnored private var backoff: Backoff
    @ObservationIgnored private var mediaBackoff: Backoff
    @ObservationIgnored private var subscribers: [UUID: AsyncStream<HostWindowEvent>.Continuation] = [:]

    public convenience init(commands: HostCommands, screens: @escaping @MainActor () -> [MacScreen]) {
        self.init(commands: commands, screens: screens, timing: LinkTiming())
    }

    init(commands: HostCommands, screens: @escaping @MainActor () -> [MacScreen], timing: LinkTiming) {
        self.commands = commands
        self.screens = screens
        self.timing = timing
        backoff = Backoff(first: timing.firstRetry, last: timing.lastRetry)
        mediaBackoff = backoff
    }

    public func start() { resume() }

    /// Streaming, or the feature is off. Asks the Host to give everything back, waits for it (4 s at most), and
    /// disconnects.
    public func suspend() async {
        await disconnect().value
        // Unless `resume` came in the meantime.
        if loop == nil { isSuspended = true }
    }

    /// Connects again after `suspend`.
    public func resume() {
        guard !isStopped, loop == nil else { return }
        isSuspended = false
        failure = nil
        backoff.reset()
        loop = Task { [teardown] in
            await teardown?.value
            await stayConnected()
        }
    }

    /// Gives everything back, disconnects, and does not come back.
    public func stop() async {
        isStopped = true
        await suspend()
        for subscriber in subscribers.values { subscriber.finish() }
        subscribers = [:]
    }

    /// Try at once: the Mac woke up or the network changed.
    public func reconnectNow() {
        guard loop != nil else { return }
        failure = nil
        mediaFailure = nil
        backoff.reset()
        mediaBackoff.reset()
        controlNap?.cancel()
        mediaNap?.cancel()
        control?.abandon()
        mediaLink?.abandon()
    }

    /// The screens of the Mac changed.
    public func screensChanged() {
        guard let control, control.greeted else { return }
        let now = screens()
        guard now != control.screens else { return }
        control.screens = now
        // A second `hello` is the only way to say it without giving every window back.
        Task {
            guard let answer = try? await control.ask(.hello(now), within: timing.requestLimit) else { return }
            if self.control === control { apply(answer) }
        }
    }

    public func events() -> AsyncStream<HostWindowEvent> {
        let (stream, subscriber) = AsyncStream.makeStream(of: HostWindowEvent.self)
        guard !isStopped else {
            subscriber.finish()
            return stream
        }
        let id = UUID()
        subscribers[id] = subscriber
        subscriber.onTermination = { [weak self] _ in
            Task { @MainActor in self?.subscribers[id] = nil }
        }
        return stream
    }

    public func take(_ address: String, width: Int, height: Int, scale: Int) async throws(HostRequestError) -> Placement {
        try await placement(ControlRequest(do: "take", address: address, width: width, height: height, scale: scale))
    }

    public func resize(_ address: String, width: Int, height: Int, scale: Int) async throws(HostRequestError) -> Placement {
        try await placement(ControlRequest(do: "resize", address: address, width: width, height: height, scale: scale))
    }

    public func give(_ address: String) async throws(HostRequestError) {
        _ = try await ask(ControlRequest(do: "give", address: address))
    }

    public func jump(to address: String) async throws(HostRequestError) {
        _ = try await ask(ControlRequest(do: "jump", address: address))
    }

    public func refreshPictures(of addresses: [String]?, width: Int) async throws(HostRequestError) {
        _ = try await ask(ControlRequest(do: "thumbnails", width: width, addresses: addresses))
    }

    public func icon(for applicationClass: String, size: Int) async -> Data? {
        (try? await ask(ControlRequest(do: "icon", class: applicationClass, size: size)))?.png
    }

    private func placement(_ request: ControlRequest) async throws(HostRequestError) -> Placement {
        guard let placement = try await ask(request).placement else { throw .incomplete }
        return placement
    }

    private func ask(_ request: ControlRequest) async throws(HostRequestError) -> HostLine {
        guard loop != nil, let control, control.greeted else { throw .disconnected }
        return try await control.ask(request, within: timing.requestLimit)
    }

    private func stayConnected() async {
        while !Task.isCancelled {
            let began = ContinuousClock.now
            let end = await connectOnce()
            guard !Task.isCancelled else { return }
            if ContinuousClock.now - began >= timing.stable { backoff.reset() }
            if end.cause == .abandoned { continue }
            if !end.greeted || end.cause == .outdated { failure = end.message }
            await nap(end.cause == .outdated ? timing.updateRetry : backoff.next(), \.controlNap)
        }
    }

    /// One life of the control channel. The media channel lives only inside it: when the control channel ends, the Host
    /// has given its windows back.
    private func connectOnce() async -> LinkEnd {
        let link = ControlLink(
            commands.control, screens: screens(), timing: timing,
            onGreeting: { [weak self] in self?.greeted($0) },
            onEvent: { [weak self] in self?.receive($0) })
        control = link
        mediaBackoff.reset()
        // Cancelled and awaited when this function returns.
        async let _: Void = stayConnectedToMedia()
        let end = await withTaskCancellationHandler {
            await link.ended()
        } onCancel: {
            Task { @MainActor in link.close() }
        }
        control = nil
        isGreeted = false
        isListed = false
        isLocked = false
        isStreaming = false
        mediaFailure = nil
        windows = []
        pictures = [:]
        return end
    }

    private func stayConnectedToMedia() async {
        while !Task.isCancelled {
            let began = ContinuousClock.now
            let link = channel.connect(commands.media, timing: timing)
            mediaLink = link
            let end = await withTaskCancellationHandler {
                if await link.greeting() {
                    isMediaUp = true
                    mediaFailure = nil
                }
                return await link.ended()
            } onCancel: {
                link.close()
            }
            mediaLink = nil
            isMediaUp = false
            guard !Task.isCancelled else { return }
            if ContinuousClock.now - began >= timing.stable { mediaBackoff.reset() }
            if end.cause == .abandoned { continue }
            if !end.greeted || end.cause == .outdated { mediaFailure = end.message }
            await nap(end.cause == .outdated ? timing.updateRetry : mediaBackoff.next(), \.mediaNap)
        }
    }

    /// Waits before the next attempt; `reconnectNow` and cancellation end the wait.
    private func nap(_ duration: Duration, _ slot: ReferenceWritableKeyPath<LiveHostSession, Task<Void, Never>?>) async {
        let nap = Task<Void, Never> { try? await Task.sleep(for: duration) }
        self[keyPath: slot] = nap
        await withTaskCancellationHandler {
            await nap.value
        } onCancel: {
            nap.cancel()
        }
    }

    private func disconnect() -> Task<Void, Never> {
        let running = loop
        loop = nil
        running?.cancel()
        let ending = Task { [teardown] in
            await teardown?.value
            await running?.value
        }
        teardown = ending
        return ending
    }

    private func greeted(_ answer: HostLine) {
        isGreeted = true
        failure = nil
        apply(answer)
        // The screens may have changed while the connection was being made.
        screensChanged()
    }

    private func apply(_ line: HostLine) {
        isLocked = line.locked ?? isLocked
        isStreaming = line.streaming ?? isStreaming
    }

    private func receive(_ line: HostLine) {
        switch line.event {
        case "windows":
            guard let list = line.windows else { return }
            apply(line)
            isListed = true
            windows = list
            let addresses = Set(list.map(\.address))
            pictures = pictures.filter { addresses.contains($0.key) }
        case "thumbnail":
            guard let address = line.address, let jpeg = line.jpeg, let width = line.width, let height = line.height,
                windows.contains(where: { $0.address == address })
            else { return }
            pictures[address] = WindowPicture(jpeg: jpeg, width: width, height: height)
        case "opened":
            guard let window = line.window, let placement = line.placement else { return }
            publish(.opened(window, placement, parent: line.parent))
        case "gone":
            guard let address = line.address else { return }
            publish(.gone(address: address, moved: line.reason == "moved"))
        case "send":
            guard let address = line.address else { return }
            publish(.sendRequested(address: address))
        default: break
        }
    }

    private func publish(_ event: HostWindowEvent) {
        for subscriber in subscribers.values { subscriber.yield(event) }
    }
}
