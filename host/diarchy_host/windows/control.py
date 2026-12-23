"""The control channel: JSON lines on stdin and stdout. Spec section 5."""
from __future__ import annotations

import asyncio
import base64
import json
import os
import queue
import re
import signal
import sys
import threading
from functools import partial

from diarchy_host import common
from diarchy_host.windows import canvas, icons, log, media, thumbnails
from diarchy_host.windows.hypr import SHORTCUT_EVENT, HyprError, Hyprland
from diarchy_host.windows.inhibit import Inhibitor
from diarchy_host.windows.journal import Journal, own
from diarchy_host.windows.placement import VIEWER_CLASS, Desk, Refused, describe, listed

PROTOCOL = 1
MAX_LINE = 8 << 20
_SILENCE_LIMIT = 12.0
_UNCLAIMED_AFTER = 10.0
_CANVAS_LINGERS = 5.0
_POLL = 0.5  # size, focus, lock and Streaming change without an event
_IDLE_POLL = 5.0  # while nothing is away; events cover the rest
_PUBLISH_APART = 0.1
_TITLES_APART = 1.0  # a terminal with a spinner in its title would fill the line to the Mac
_STREAMING_EVERY = 2.0
_END_RETRY = 1.0
_PICTURES_AT_ONCE = 6
_ADDRESS = re.compile(r"0x[0-9a-f]{1,16}")


class Output:
    """Writes lines from a thread of its own: a Mac that reads slowly never holds up a window."""

    def __init__(self, descriptor: int, failed) -> None:
        self.descriptor = descriptor
        self.failed = failed
        self.lines: queue.SimpleQueue[bytes | None] = queue.SimpleQueue()
        self.thread = threading.Thread(target=self._write, daemon=True)
        self.thread.start()

    def send(self, message: dict) -> None:
        self.lines.put(json.dumps(message, separators=(",", ":")).encode() + b"\n")

    def _write(self) -> None:
        while (line := self.lines.get()) is not None:
            view = memoryview(line)
            try:
                while view:
                    view = view[os.write(self.descriptor, view):]
            except OSError:
                self.failed()
                return

    def close(self) -> None:
        self.lines.put(None)
        self.thread.join(1.0)


def _number(request: dict, name: str, allowed: range) -> int:
    value = request.get(name)
    if type(value) is not int or value not in allowed:
        raise Refused("usage", f"`{name}` must be an integer from {allowed.start} to {allowed.stop - 1}")
    return value


def _address(request: dict) -> str:
    value = request.get("address")
    if not isinstance(value, str) or not _ADDRESS.fullmatch(value):
        raise Refused("usage", "`address` must be the address of a window")
    return value


def _screens(request: dict) -> list[dict]:
    screens = request.get("screens")
    if not isinstance(screens, list):
        raise Refused("usage", "`screens` must be a list")
    for screen in screens:
        if not isinstance(screen, dict):
            raise Refused("usage", "a screen has `width`, `height` and `scale`")
        _number(screen, "width", range(1, 16385))
        _number(screen, "height", range(1, 16385))
        _number(screen, "scale", range(1, 3))
    return screens


def _size(request: dict) -> tuple[int, int, int]:
    return (_number(request, "width", range(1, 16385)), _number(request, "height", range(1, 16385)),
            _number(request, "scale", range(1, 3)))


def _untitled(state: dict) -> dict:
    return {**state, "windows": [{**window, "title": ""} for window in state["windows"]]}


def _alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass
    return True


class Control:
    def __init__(self, hypr: Hyprland, journal: Journal, output_descriptor: int) -> None:
        self.hypr = hypr
        self.desk = Desk(hypr, journal)
        self.inhibitor = Inhibitor()
        self.loop = asyncio.get_running_loop()
        self.output = Output(output_descriptor, lambda: self.loop.call_soon_threadsafe(self.end))
        self.ended = self.loop.create_future()
        self.lock = asyncio.Lock()  # one change of the windows at a time
        self.changed = asyncio.Event()
        self.tasks: set[asyncio.Task] = set()
        self.greeted = False
        self.streaming = False
        self.last_heard = self.loop.time()
        self.published: dict | None = None
        self.published_at = 0.0
        self.empty_since: dict[int, float] = {}  # by the scale of a canvas without windows
        self.input = bytearray()
        self.dismissed = asyncio.Event()  # another process wants the windows: a new channel, or `restore`
        self.taken_over = False

    def end(self, restore: bool = True) -> None:
        if not self.ended.done():
            self.ended.set_result(restore)

    def signalled(self, number: int) -> None:
        """SIGUSR1 comes from a newer channel, which takes the windows over as they are; SIGTERM from `restore`."""
        if number == signal.SIGUSR1:
            self.taken_over = True
        if number in (signal.SIGUSR1, signal.SIGTERM):
            self.dismissed.set()
        self.end(number != signal.SIGUSR1)

    def _start(self, coroutine) -> None:
        task = self.loop.create_task(coroutine)
        self.tasks.add(task)
        task.add_done_callback(self._finished)

    def _finished(self, task: asyncio.Task) -> None:
        self.tasks.discard(task)
        if not task.cancelled() and task.exception() is not None:
            log("a task failed", task.exception())
            self.end()

    def _read(self, descriptor: int) -> None:
        """Cuts what arrived into requests; the end of the input ends the channel."""
        try:
            data = os.read(descriptor, 65536)
        except BlockingIOError:
            return
        except OSError:
            data = b""
        self.input += data
        *lines, rest = self.input.split(b"\n")
        self.input = bytearray(rest)
        for line in lines:
            self._line(bytes(line))
        if not data or len(rest) > MAX_LINE:
            self.loop.remove_reader(descriptor)
            self.end()

    def _line(self, line: bytes) -> None:
        self.last_heard = self.loop.time()
        try:
            request = json.loads(line)
        except ValueError:
            request = None
        if not isinstance(request, dict) or type(request.get("id")) is not int:
            log("ignored a line that is no request")
            return
        self._start(self._answer(request))

    async def _answer(self, request: dict) -> None:
        try:
            result = await self._handle(request)
        except Refused as error:
            failure = {"code": error.code, "message": error.message}
        except HyprError as error:
            log(f"{request.get('do')}: {error}")
            failure = {"code": "hyprland", "message": "The host's window manager did not do it. Try again."}
        except Exception as error:  # noqa: BLE001 - one broken request must not end the channel and move every window
            log(f"{request.get('do')} failed", error)
            failure = {"code": "internal", "message": "The host could not do it. Try again."}
        else:
            self.output.send({"id": request["id"], "ok": True, **result})
            if request.get("do") == "hello":
                self._greet()
            self.changed.set()
            return
        self.output.send({"id": request["id"], "ok": False, "error": failure})
        self.changed.set()

    async def _handle(self, request: dict) -> dict:
        do = request.get("do")
        if do == "ping":
            return {}
        if do == "hello":
            return await self._hello(request)
        handler = {"take": self._take, "resize": self._resize, "give": self._give, "jump": self._jump,
                   "thumbnails": self._thumbnails, "icon": self._icon}.get(do)
        if handler is None:
            raise Refused("usage", f"unknown request: {do}")
        if not self.greeted:
            raise Refused("usage", "`hello` comes first")
        return await handler(request)

    def _greet(self) -> None:
        """Every answered `hello` is followed by the list of windows, also when nothing changed or there is none."""
        self.published = None
        try:
            self._publish()
        except HyprError as error:
            log(str(error))

    async def _hello(self, request: dict) -> dict:
        """The first one opens the channel; a later one brings the screens of the Mac after they changed."""
        screens = _screens(request)
        self.streaming = await self._streaming_now()
        self.desk.screens = screens
        answer = {"protocol": PROTOCOL, "agent_version": common.agent_version(), "locked": self.hypr.locked(),
                  "streaming": self.streaming}
        if request.get("protocol") == PROTOCOL and not self.greeted:
            self.greeted = True
            self._set_up_hyprland()
            self.loop.call_later(_UNCLAIMED_AFTER, lambda: self._start(self._return_unclaimed()))
            self._start(self._watch())
        return answer

    def _set_up_hyprland(self) -> None:
        """What the channel needs set in Hyprland, at its start and after a reload, which drops it. It works without,
        so a refusal is only reported."""
        keyboard = "hl-virtual-keyboard-" + media.engine_path().name
        for step in (self.hypr.bind_shortcut, partial(self.hypr.release_keys_on_close, keyboard)):
            try:
                step()
            except HyprError as error:
                log(str(error))

    async def _in_thread(self, function, *arguments):
        """For slow work. A daemon thread, unlike the loop's pool, never delays the end of the process."""
        done = self.loop.create_future()

        def settle(result, error: BaseException | None) -> None:
            if done.cancelled():
                return
            if error is None:
                done.set_result(result)
            else:
                done.set_exception(error)

        def work() -> None:
            try:
                result, failure = function(*arguments), None
            except BaseException as error:  # noqa: BLE001 - handed to the waiting task
                result, failure = None, error
            try:
                self.loop.call_soon_threadsafe(settle, result, failure)
            except RuntimeError:
                pass  # the loop is closed: nobody waits any more

        threading.Thread(target=work, daemon=True).start()
        return await done

    async def _streaming_now(self) -> bool:
        # The display unit runs first and places its output, so it counts too.
        units = (common.UNIT_STREAM_SUNSHINE, common.UNIT_STREAM_DISPLAY)
        return await self._in_thread(lambda: any(common.unit_running(unit) for unit in units))

    def _refuse_when_closed(self) -> None:
        if self.hypr.locked():
            raise Refused("locked", "Unlock the host first.")
        if self.streaming:
            raise Refused("streaming", "Stop Streaming first.")

    async def _place(self, request: dict) -> dict:
        address, (width, height, scale) = _address(request), _size(request)
        self.streaming = await self._streaming_now()  # the last look can be seconds old
        self._refuse_when_closed()
        placement = await self.desk.take(address, width, height, scale)
        self.inhibitor.hold(True)
        return {"placement": placement}

    async def _take(self, request: dict) -> dict:
        async with self.lock:
            return await self._place(request)

    async def _resize(self, request: dict) -> dict:
        async with self.lock:
            if _address(request) not in self.desk.held:
                raise Refused("not_found", "That window is not on the Mac any more.")
            return await self._place(request)

    async def _give(self, request: dict) -> dict:
        address = _address(request)
        async with self.lock:
            self.desk.give(address)
        return {}

    async def _jump(self, request: dict) -> dict:
        address = _address(request)
        async with self.lock:
            if address in self.desk.held:
                raise Refused("usage", "That window is on the Mac.")
            if self.hypr.locked():
                raise Refused("locked", "Unlock the host first.")
            if self.hypr.client(address) is None:
                raise Refused("not_found", "That window is not on the host any more.")
            self.hypr.focus(address)
            self.hypr.raise_window(address)
        return {}

    async def _thumbnails(self, request: dict) -> dict:
        width = _number(request, "width", range(16, 4097))
        addresses = request.get("addresses")
        if addresses is not None and not isinstance(addresses, list):
            raise Refused("usage", "`addresses` must be a list")
        if self.hypr.locked():
            raise Refused("locked", "Unlock the host first.")
        scales = {monitor["id"]: monitor.get("scale") or 1 for monitor in self.hypr.monitors()}
        wanted = [client for client in self.hypr.clients()
                  if listed(client) and (addresses is None or client["address"] in addresses)]
        gate = asyncio.Semaphore(_PICTURES_AT_ONCE)

        async def one(client: dict) -> None:
            async with gate:
                # grim scales the window's buffer, which has the pixels of its monitor's scale, and cuts the result
                # to whole pixels. Never enlarge it.
                pixels = client["size"][0] * scales.get(client["monitor"], 1)
                picture = await thumbnails.capture(client["stableId"], min(1, (width + 0.25) / pixels),
                                                   self.hypr.instance.wl_socket)
            size = thumbnails.jpeg_size(picture) if picture else None
            if size and not self.hypr.locked():
                self.output.send({"event": "thumbnail", "address": client["address"],
                                  "jpeg": base64.b64encode(picture).decode(), "width": size[0], "height": size[1]})

        await asyncio.gather(*(one(client) for client in wanted))
        return {}

    async def _icon(self, request: dict) -> dict:
        application_class = request.get("class")
        if not isinstance(application_class, str) or not application_class:
            raise Refused("usage", "`class` must be a window class")
        size = _number(request, "size", range(8, 1025))
        picture = await self._in_thread(icons.png, application_class, size)
        if picture is None:
            raise Refused("not_found", "The host has no icon for this application.")
        return {"png": base64.b64encode(picture).decode()}

    async def _events(self) -> None:
        connection = self.hypr.event_socket()
        buffer = b""
        try:
            while data := await self.loop.sock_recv(connection, 65536):
                *lines, buffer = (buffer + data).split(b"\n")
                for line in lines:
                    name, _, value = line.decode(errors="replace").partition(">>")
                    try:
                        if name == "configreloaded" and self.greeted:
                            self._set_up_hyprland()
                            self.desk.apply_props()
                        elif name == "custom" and value == SHORTCUT_EVENT and self.greeted:
                            self._send_requested()
                    except HyprError as error:  # one refused call must not end the channel
                        log(str(error))
                    self.changed.set()
        finally:
            connection.close()
        self.end()  # Hyprland closed its events: it is ending

    def _send_requested(self) -> None:
        address = self.hypr.active_address()
        client = self.hypr.client(address) if address else None
        if client and address not in self.desk.held and client.get("class") != VIEWER_CLASS:
            self.output.send({"event": "send", "address": address})

    async def _watch(self) -> None:
        streaming_seen = self.loop.time()
        held_back = None  # how long a list that only differs in titles still has to wait
        while True:
            away = self.desk.held or self.desk.owed or self.desk.canvases.sizes
            poll = _POLL if away else _IDLE_POLL
            try:
                await asyncio.wait_for(self.changed.wait(), min(poll, held_back or poll))
            except TimeoutError:
                pass
            if self.ended.done():  # before Python 3.12, `wait_for` can swallow the cancel of the shutdown
                return
            self.changed.clear()
            if self.loop.time() - streaming_seen >= (_STREAMING_EVERY if away else _IDLE_POLL):
                self.streaming = await self._streaming_now()
                streaming_seen = self.loop.time()
            try:
                async with self.lock:
                    await self._tidy()
                held_back = self._publish()
            except HyprError as error:  # a window that closes mid-way; the next look sorts it out
                log(str(error))
            await asyncio.sleep(_PUBLISH_APART)

    async def _tidy(self) -> None:
        for address in list(self.desk.owed):
            self.desk.try_give(address)
        if self.streaming:  # the Mac takes everything back first; this is for one that did not
            for address in list(self.desk.held):
                if self.desk.try_give(address):
                    self.output.send({"event": "gone", "address": address, "reason": "moved"})
        for event in await self.desk.reconcile():
            self.output.send(event)
        self.inhibitor.hold(bool(self.desk.held))
        self._remove_left_canvases()

    def _remove_left_canvases(self) -> None:
        """A canvas goes a while after its last window left, so that one that comes back finds it."""
        if not self.desk.canvases.sizes or not self.desk.has_screen():
            return
        now = self.loop.time()
        self.empty_since = {scale: self.empty_since.get(scale, now) for scale in self.desk.canvases.empty()}
        for scale, since in self.empty_since.items():
            if self.streaming or now - since >= _CANVAS_LINGERS:
                self.desk.canvases.remove(scale)

    def _publish(self) -> float | None:
        """Sends the list of windows when it changed. A change of titles only waits until `_TITLES_APART` after the
        last list; the time left of that is returned."""
        monitors = {monitor["id"]: monitor["name"] for monitor in self.hypr.monitors()}
        active = self.hypr.active_address()
        state = {
            "windows": [describe(client, monitors, active, client["address"] in self.desk.held)
                        for client in self.hypr.clients() if listed(client)],
            "locked": self.hypr.locked(), "streaming": self.streaming,
        }
        if state == self.published:
            return None
        if self.published and _untitled(state) == _untitled(self.published):
            left = self.published_at + _TITLES_APART - self.loop.time()
            if left > 0:
                return left
        self.published, self.published_at = state, self.loop.time()
        self.output.send({"event": "windows", **state})
        return None

    async def _return_unclaimed(self) -> None:
        async with self.lock:
            for address, placement in list(self.desk.held.items()):
                if placement is None:
                    self.desk.try_give(address)
        self.changed.set()

    async def _silence(self) -> None:
        while (left := self.last_heard + _SILENCE_LIMIT - self.loop.time()) > 0:
            await asyncio.sleep(left)
        self.end()

    async def serve(self, input_descriptor: int) -> None:
        """Until the input ends, a signal, silence or a failure; then every window goes back."""
        restore = True
        try:
            self._adopt_canvases()
            self.loop.add_reader(input_descriptor, self._read, input_descriptor)
            self._start(self._silence())
            self._start(self._events())
            restore = await self.ended
        finally:
            self.loop.remove_reader(input_descriptor)
            tasks = list(self.tasks)
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            self.inhibitor.hold(False)
            if restore:
                await self._give_everything_back()
            self.output.close()

    async def _give_everything_back(self) -> None:
        """At the end of the channel. Without a screen, or while Hyprland refuses, the windows would stay where nobody
        sees them: wait and try again. The lock stays ours, so a new channel can still take them over."""
        while not self.taken_over:
            try:
                if not self.desk.journal.windows or self.desk.has_screen():
                    self.restore()
            except HyprError as error:
                log(str(error))
            if not self.desk.journal.windows or self.dismissed.is_set() or not _alive(self.hypr.instance.pid):
                return
            try:
                await asyncio.wait_for(self.dismissed.wait(), _END_RETRY)
            except TimeoutError:
                pass

    def _adopt_canvases(self) -> None:
        """Canvases of an earlier channel keep their size, so that its windows stay where they are."""
        for monitor in self.hypr.monitors():
            if canvas.scale_of(monitor["name"]):
                self.desk.canvases.adopt(monitor)

    def restore(self) -> None:
        """Every window back, the canvases and the shortcut gone."""
        for step in (self.desk.give_all, self.desk.release_canvases, self.hypr.unbind_shortcut):
            try:
                step()
            except HyprError as error:
                log(str(error))
            except Exception as error:  # noqa: BLE001 - also a bug must not skip the steps that follow
                log("giving back failed", error)


async def run(hypr: Hyprland) -> None:
    loop = asyncio.get_running_loop()
    control: Control | None = None
    early: list[int] = []

    def signalled(number: int) -> None:
        if control is None:
            early.append(number)
        else:
            control.signalled(number)

    for number in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT, signal.SIGUSR1):
        loop.add_signal_handler(number, signalled, number)
    descriptor = await own(hypr.instance.runtime, signal.SIGUSR1)
    try:
        journal = Journal(hypr.instance.runtime, hypr.instance.signature)
        journal.load()
        control = Control(hypr, journal, sys.stdout.fileno())
        for number in early:
            control.signalled(number)
        await control.serve(sys.stdin.fileno())
    finally:
        os.close(descriptor)
