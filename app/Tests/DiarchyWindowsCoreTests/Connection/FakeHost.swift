import Foundation
import Testing

@testable import DiarchyWindowsCore

/// The two programs of a Host, played by Python on this Mac. Each start reads `control.mode` or `media.mode`, so a test
/// can change how the next connection behaves, and each program writes what it gets to `control.log` or `media.log`.
struct FakeHostPrograms {
    let directory: URL

    /// The folders of this test run. They go when it ends: a program may write its log until then.
    private static let folders: URL = {
        atexit { try? FileManager.default.removeItem(at: FakeHostPrograms.folders) }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("diarchy-fake-hosts-\(UUID().uuidString)", isDirectory: true)
    }()

    init(control: String = "ok", media: String = "ok") throws {
        directory = Self.folders.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.controlProgram.write(to: file("control.py"), atomically: true, encoding: .utf8)
        try Self.mediaProgram.write(to: file("media.py"), atomically: true, encoding: .utf8)
        set(control: control, media: media)
    }

    var commands: HostCommands {
        HostCommands(
            control: [Self.python, file("control.py").path], media: [Self.python, file("media.py").path])
    }

    /// The interpreter itself. `/usr/bin/python3` is a launcher that searches Xcode for it while the answer is not cached, as
    /// on a new CI machine: seconds of work for each of the dozens of programs that the tests start at once.
    private static let python: String = {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        process.arguments = ["-p"]
        process.standardOutput = output
        try! process.run()
        // Not `waitUntilExit`: it runs the main run loop, where another test can ask for this value meanwhile.
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines) + "/usr/bin/python3"
    }()

    func file(_ name: String) -> URL { directory.appendingPathComponent(name) }

    func set(control: String? = nil, media: String? = nil) {
        if let control { try? control.write(to: file("control.mode"), atomically: true, encoding: .utf8) }
        if let media { try? media.write(to: file("media.mode"), atomically: true, encoding: .utf8) }
    }

    /// The lines of `control.log` or `media.log`, split into words.
    func log(_ channel: String) -> [[String]] {
        let text = (try? String(contentsOf: file("\(channel).log"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map { $0.split(separator: " ").map(String.init) }
    }

    func entries(_ channel: String, _ first: String) -> [[String]] { log(channel).filter { $0.first == first } }

    /// Every program that was started, so a test can see that none is left.
    func processes(_ channel: String) -> [pid_t] { entries(channel, "start").compactMap { pid_t($0[1]) } }

    private static let controlProgram = #"""
        import base64, json, os, sys, time

        directory = os.path.dirname(os.path.abspath(__file__))

        def log(*words):
            with open(os.path.join(directory, "control.log"), "a") as file:
                file.write(" ".join(str(word) for word in words) + "\n")

        def send(value):
            sys.stdout.write(json.dumps(value) + "\n")
            sys.stdout.flush()

        def window(address):
            return {"address": address, "toplevel": "18" + address, "class": "foot", "title": "a title", "workspace": "1",
                    "monitor": "eDP-1", "width": 800, "height": 600, "focused": False, "terminal": True, "taken": False}

        def windows(addresses, locked=False, streaming=False):
            send({"event": "windows", "windows": [window(a) for a in addresses], "locked": locked,
                  "streaming": streaming, "later": 1})

        mode = open(os.path.join(directory, "control.mode")).read()
        log("start", os.getpid())
        if mode == "missing":
            sys.exit(127)
        if mode == "refused":
            print("diarchy-ssh: route=lan", file=sys.stderr)
            # A line may come in pieces.
            for piece in ("diarchy-ssh: host key ", "not confirmed.", "\n", "\n"):
                sys.stderr.write(piece)
                sys.stderr.flush()
                time.sleep(0.05)
            sys.exit(255)

        silent = False
        held = None
        for line in sys.stdin:
            request = json.loads(line)
            do, number = request["do"], request["id"]
            if do == "hello":
                log("hello", number, json.dumps(request["screens"], separators=(",", ":"), sort_keys=True),
                    request["protocol"])
            else:
                log(do, number, request.get("address", ""), request.get("width", ""), request.get("height", ""),
                    request.get("scale", ""), ",".join(request.get("addresses", [])))
            if mode == "deaf" or silent:
                continue
            answer = {"id": number, "ok": True, "unknown": [1]}
            if do == "hello":
                answer.update(protocol=2 if mode == "newer" else 1, agent_version="test", locked=mode == "locked",
                              streaming=mode == "streaming")
                send(answer)
                if mode == "slow-list":
                    time.sleep(0.6)
                windows(["0xa", "0xb"], locked=mode == "locked", streaming=mode == "streaming")
                continue
            if do in ("take", "resize"):
                address = request["address"]
                if address == "0xlocked":
                    send({"id": number, "ok": False, "error": {"code": "locked", "message": "Unlock the host first"}})
                    continue
                if address == "0xmute":
                    continue
                answer["placement"] = {
                    "address": address, "toplevel": "18" + address, "output": "DIARCHY-W2", "x": -500, "y": -9000,
                    "width": request["width"], "height": request["height"], "scale": request["scale"]}
                if address == "0xslow":
                    held = answer
                    continue
            elif do == "thumbnails":
                for address in request.get("addresses", ["0xa", "0xb", "0xnone"]):
                    send({"event": "thumbnail", "address": address, "jpeg": base64.b64encode(address.encode()).decode(),
                          "width": request["width"], "height": 90})
            elif do == "icon":
                if request["class"] != "foot":
                    send({"id": number, "ok": False, "error": {"code": "not_found", "message": "No icon."}})
                    continue
                answer["png"] = base64.b64encode(b"icon %d" % request["size"]).decode()
            elif do == "jump" and request["address"].startswith("do:"):
                what = request["address"][3:]
                if what == "events":
                    send({"event": "opened", "placement": {
                        "address": "0xc", "toplevel": "180xc", "output": "DIARCHY-W2", "x": 1, "y": 2, "width": 3,
                        "height": 4, "scale": 2}, "window": window("0xc"), "parent": "0xa"})
                    send({"event": "something-new", "windows": 3})
                    send({"event": "gone", "address": "0xa", "reason": "moved"})
                    send({"event": "gone", "address": "0xb", "reason": "closed"})
                    send({"event": "send", "address": "0xc"})
                elif what == "close-b":
                    windows(["0xa"])
                elif what == "lock":
                    windows(["0xa", "0xb"], locked=True)
                elif what == "stream":
                    windows(["0xa", "0xb"], streaming=True)
                elif what == "silent":
                    send(answer)
                    silent = True
                    continue
                elif what == "die":
                    print("the host's agent ended", file=sys.stderr)
                    sys.exit(1)
                elif what == "flood":
                    sys.stdout.write("x" * (9 << 20))
                    sys.stdout.flush()
                    continue
            send(answer)
            if held and do != "ping":
                send(held)
                held = None

        log("eof")
        if mode == "stuck":
            time.sleep(60)
        if mode == "slow":
            time.sleep(0.4)
        log("gave-back")
        """#

    private static let mediaProgram = #"""
        import json, os, struct, sys, time

        directory = os.path.dirname(os.path.abspath(__file__))
        def log(*words):
            with open(os.path.join(directory, "media.log"), "a") as file:
                file.write(" ".join(str(word) for word in words) + "\n")

        def send(kind, stream, payload=b""):
            sys.stdout.buffer.write(struct.pack(">IBI", len(payload), ord(kind), stream) + payload)
            sys.stdout.buffer.flush()

        def micros():
            return int(time.time() * 1e6)

        def read(count):
            data = sys.stdin.buffer.read(count)
            if len(data) < count:
                log("eof")
                sys.exit(0)
            return data

        mode = open(os.path.join(directory, "media.mode")).read()
        log("start", os.getpid())
        if mode == "missing":
            print("diarchy-windows: the window engine is not built", file=sys.stderr)
            sys.exit(1)
        while mode == "late" and not os.path.exists(os.path.join(directory, "greet")):
            # The tests are gone, and nobody will ever say it.
            if os.getppid() == 1:
                sys.exit(1)
            time.sleep(0.01)
        if mode == "hang":
            time.sleep(60)
        send("H", 0, json.dumps({"protocol": 2 if mode == "newer" else 1, "version": "test"}).encode())

        while True:
            size, kind, stream = struct.unpack(">IBI", read(9))
            payload = read(size)
            kind = chr(kind)
            log("frame", kind, stream, payload.hex()[:64] or "-")
            if mode == "mute":
                continue
            if kind == "P":
                send("p", 0, payload[:8] + struct.pack(">Q", micros()))
            if kind != "T" or not payload.startswith(b"do:"):
                continue
            what = payload[3:].decode()
            if what == "pictures":
                for number in range(1, 20001):
                    send("T", stream, str(number).encode())
                send("V", stream, struct.pack(">IQHHB", 7, micros(), 640, 480, 1) + b"\x00\x00\x00\x01\x40")
                send("?", stream, b"from a later version")
            elif what == "close":
                send("T", stream, b"last")
                send("X", stream, b'{"reason":"closed"}')
                send("T", stream, b"after the end")
            elif what == "ping":
                send("P", 0, b"12345678")
            elif what == "die":
                sys.exit(1)
            elif what == "deaf":
                log("deaf")
                while True:
                    time.sleep(0.05)
                    send("P", 0, b"stillhre")
        """#
}

extension LinkTiming {
    /// Short enough for tests, long enough for a busy Mac.
    static let fast = LinkTiming(
        connectLimit: .seconds(10), requestLimit: .seconds(10), controlPing: .milliseconds(100),
        controlSilence: .seconds(5), mediaPing: .milliseconds(100), mediaSilence: .seconds(5),
        firstRetry: .milliseconds(50), lastRetry: .milliseconds(200), updateRetry: .seconds(60), goodbye: .seconds(2))
}

extension FakeHostPrograms {
    struct Timeout: Error {}

    /// Waits for `condition`, which something on another thread or actor makes true.
    @MainActor
    static func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw Timeout() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Whether a program that a test started is still there.
    static func isRunning(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }
}
