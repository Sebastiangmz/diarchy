import AVFoundation
import DiarchyWindowsCore

/// Receives the messages of one stream on the media channel's queue. Pictures go to the display layer's renderer from
/// there, so a busy main thread does not delay them; everything else goes to the main actor, in order.
///
/// `@unchecked Sendable`: `lock` protects `stream`, `decoder`, `size`, `seen`, `unacknowledged` and every use of
/// `renderer`.
final class HostPictureSink: @unchecked Sendable {
    enum Event: Sendable {
        /// The pictures have this size in pixels from now on.
        case size(width: Int, height: Int)
        case title(String)
        case cursor(RemoteCursor)
        case closed(reason: String)
    }

    private let lock = NSLock()
    private let channel: any MediaChannel
    private let renderer: AVSampleBufferVideoRenderer
    private let deliver: @MainActor (HostPictureSink, Event) -> Void
    private var stream: UInt32 = 0
    private var decoder = HostPictureDecoder()
    private var size = (width: 0, height: 0)
    private var seen: Bool
    private var unacknowledged: [UInt32] = []
    private var observers: [any NSObjectProtocol] = []

    @MainActor
    init(
        channel: any MediaChannel, layer: AVSampleBufferDisplayLayer, seen: Bool,
        deliver: @escaping @MainActor (HostPictureSink, Event) -> Void
    ) {
        self.channel = channel
        self.seen = seen
        renderer = layer.sampleBufferRenderer
        self.deliver = deliver
        // A decoder can fail after a picture was taken, also when no further picture comes: a still window. The main
        // queue, because a flush made with `lock` held can post one of these again.
        observers = [
            (AVSampleBufferVideoRenderer.didFailToDecodeNotification, true),
            (AVSampleBufferVideoRenderer.requiresFlushToResumeDecodingDidChangeNotification, false),
        ].map { name, failed in
            NotificationCenter.default.addObserver(forName: name, object: renderer, queue: .main) { [weak self] _ in
                self?.recover(failed: failed)
            }
        }
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    /// Opens the stream. `first` asks the Host for pictures.
    @MainActor
    func open(with first: MediaMessage) -> UInt32 {
        let number = channel.open { [self] message in receive(message) }
        lock.withLock { stream = number }
        channel.send(first, on: number)
        return number
    }

    /// While nobody sees the window its pictures are not acknowledged: the Host stops after two of them, and goes on with
    /// its newest one when the window is seen again.
    func setSeen(_ seen: Bool) {
        lock.withLock {
            self.seen = seen
            guard seen else { return }
            for sequence in unacknowledged { channel.send(.acknowledge(sequence: sequence), on: stream) }
            unacknowledged = []
        }
    }

    private func receive(_ message: MediaMessage) {
        switch message {
        case .video(let picture): show(picture)
        case .title(let title): report(.title(title))
        case .cursor(let cursor): report(.cursor(cursor))
        case .close(let reason): report(.closed(reason: reason))
        default: break
        }
    }

    private func show(_ picture: VideoPicture) {
        lock.lock()
        defer { lock.unlock() }
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { restart() }
        switch decoder.sample(for: picture) {
        case .show(let sample):
            renderer.enqueue(sample)
            if size != (picture.width, picture.height) {
                size = (picture.width, picture.height)
                report(.size(width: picture.width, height: picture.height))
            }
        case .needsKeyFrame: channel.send(.keyFrameRequest, on: stream)
        case .skip: break
        }
        // Acknowledged also when it could not be shown: the source must go on sending.
        if seen {
            channel.send(.acknowledge(sequence: picture.sequence), on: stream)
        } else {
            unacknowledged.append(picture.sequence)
        }
    }

    private func recover(failed: Bool) {
        lock.withLock {
            guard failed || renderer.requiresFlushToResumeDecoding else { return }
            restart()
            channel.send(.keyFrameRequest, on: stream)
        }
    }

    /// Called with `lock` held.
    private func restart() {
        renderer.flush()
        decoder.reset()
    }

    private func report(_ event: Event) {
        // The main queue keeps the order of the messages; unstructured tasks would not promise it.
        DispatchQueue.main.async { MainActor.assumeIsolated { self.deliver(self, event) } }
    }
}
