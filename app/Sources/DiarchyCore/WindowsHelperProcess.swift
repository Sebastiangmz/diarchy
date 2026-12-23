import Foundation

/// Diarchy Windows.app as a child with pipes on its standard input and output.
public protocol HelperProcess: ChildProcess {
    /// Writes to its input without ever blocking.
    func send(_ line: Data)
    /// Ends its input, which tells it to give every window back and exit.
    func closeInput()
}

/// Starts the helper; `onLine` gets each line it prints, one at a time.
public typealias HelperLauncher =
    @Sendable (_ onLine: @escaping @Sendable (String) -> Void) throws -> any HelperProcess

public final class WindowsHelperProcess: HelperProcess, @unchecked Sendable {  // `input` is guarded by `lock`
    private let child: SpawnedProcess
    private let lock = NSLock()
    private var input: Int32?

    private init(child: SpawnedProcess, input: Int32) {
        self.child = child
        self.input = input
    }

    deinit { closeInput() }

    /// The executable inside the app bundle at `bundle`. It runs as a child of the app, so that macOS asks for and
    /// keeps its permissions under the name of the app.
    public static func executable(in bundle: URL) -> String {
        bundle.appendingPathComponent("Contents/Helpers/Diarchy Windows.app/Contents/MacOS/DiarchyWindows").path
    }

    /// Its stderr is discarded: nothing of the windows belongs in a log.
    public static func launch(
        executable: String, onLine: @escaping @Sendable (String) -> Void
    ) throws -> WindowsHelperProcess {
        let input = try PosixSpawn.makePipe(for: executable)
        let output: (read: Int32, write: Int32)
        do {
            output = try PosixSpawn.makePipe(for: executable)
        } catch {
            PosixSpawn.closeAll(input.read, input.write)
            throw error
        }
        let pid: Int32
        do {
            pid = try PosixSpawn.start(
                executable: executable, arguments: [], environment: nil, stdin: input.read, stdout: output.write,
                stderr: nil)
        } catch {
            PosixSpawn.closeAll(input.read, input.write, output.read, output.write)
            throw error
        }
        PosixSpawn.closeAll(input.read, output.write)
        // A helper that stopped reading must not block the app; a command is below PIPE_BUF, so it is never cut.
        _ = fcntl(input.write, F_SETFL, fcntl(input.write, F_GETFL) | O_NONBLOCK)
        let child = SpawnedProcess(pid: pid)
        let reader = PipeReader(descriptor: output.read, emitter: LineEmitter(onLine), keepsOutput: false)
        // The ssh processes of the helper can hold the pipe open after it ended.
        Task.detached {
            _ = await child.waitForExit()
            reader.abandon()
        }
        return WindowsHelperProcess(child: child, input: input.write)
    }

    public func send(_ line: Data) {
        lock.withLock {
            guard let input else { return }
            line.withUnsafeBytes { buffer in
                while write(input, buffer.baseAddress, buffer.count) < 0, errno == EINTR {}
            }
        }
    }

    public func closeInput() {
        lock.withLock {
            if let input { close(input) }
            input = nil
        }
    }

    public var pid: Int32 { child.pid }
    public var hasExited: Bool { child.hasExited }
    public func waitForExit() async -> Int32 { await child.waitForExit() }
    public func terminate() { child.terminate() }
    public func kill() { child.kill() }
}
