# Windows of both computers: design

Status: accepted for implementation, 2026-12-23. Branch `feat/windows`, on top of `feat/permanent-link`.

## 1. Goal

One view shows the windows of the Mac and of the Host together. From there the user jumps to any window, or passes it to
the other computer. A passed window keeps running where it was opened. Only its picture travels to the other computer, and
the pointer, the keys and the scrolling travel back. So the application does not have to exist on both computers.

Three parts, each useful alone:

1. **Host window on the Mac.** It leaves the Host's screen and becomes a normal Mac window: it can be resized, tiled and
   closed, and the usual Mac shortcuts work in it.
2. **Overview.** A full-screen panel with a live picture of every window of both computers. Click: go to it. Drag to the
   other side: pass it.
3. **Mac window on the Host.** It becomes a normal window of the Host's desktop. On the Mac a card lies over it, with a
   button to bring it back.

Not in this version: sound (it plays where the application runs), dragging a window over the screen edge, files dragged
into a passed window, more than one Mac.

## 2. Words

- **Canvas**: an output of the Host that no screen shows. Host windows live on it while they are on the Mac.
- **Taken window**: a Host window that is on the Mac. **Give back**: return it to the Host's screen.
- **Sent window**: a Mac window that is shown on the Host.
- **Control channel**, **media channel**: the two SSH sessions of section 4.
- **Engine**: the program on the Host that captures, encodes, decodes and handles input.

## 3. Measured facts this design rests on

Measured on an Omarchy 4.6 laptop (Hyprland 0.57.2, Intel Arc) and a MacBook Air (macOS 27.3) over Wi-Fi, 2026-12-23.

| Fact | Value |
|---|---|
| Key pressed on the Mac until the changed picture is decoded on the Mac, canvas at 60 Hz | p50 31 ms, p95 42 ms |
| The same with the canvas at 120 Hz | p50 23 ms, p95 33 ms |
| Encoding on the Host, 1000x700 / 2800x1720 | 2 ms / 7 ms |
| Key posted to a Mac window until its picture is encoded on the Mac | p50 20 ms, p95 31 ms |
| Creating the canvas | 49 ms |

- `ext_foreign_toplevel_image_capture_source_manager_v1` captures one window without its border, shadow and opacity. Its
  identifier is `stableId` in `hyprctl -j clients`. The picture is cut at the window's edges, menus included.
- A captured window gets a new frame each time *anything* on its output is drawn. A still window next to a busy one is
  captured 60 times a second. Section 7.3 deals with that.
- Omarchy gives every monitor a block of ten workspaces, keeps that in a file, and rearranges workspaces on each monitor
  change. An output per window would fill that file. One canvas costs one block, and focus and workspaces stay as they are.
- Hyprland places `auto` monitors to the right of the largest right edge of the fixed ones, but never left of 0. A canvas
  whose right edge is at -10 moves nothing.
- Lan Mouse on the Host puts a strip of 1 pixel on the edge of every output that has no neighbour there, canvases too. The
  pointer must not touch it: section 7.4.
- Sunshine needs a layout that starts at 0,0. The canvas and Streaming never run together.
- A Mac window accepts events sent to its process only with the window number in event field 51 and the position set with
  `CGEventSetWindowLocation` (both undocumented), and clicks only while its application is active. A session event tap, which
  is what Lan Mouse uses, does not see such events, so nothing is sent back to the Host in a loop.

## 4. Processes and channels

```
Mac                                                        Host
Diarchy.app (menu bar)
  └─ Diarchy Windows.app (child, JSON lines on its pipes)
       ├─ diarchy-ssh --own -- diarchy-windows control  ─►  diarchy-windows control   (Python: Hyprland, placement)
       └─ diarchy-ssh --own -- diarchy-windows media  ───►  diarchy-window-engine     (C: capture, video, input)
```

- **Diarchy Windows.app** is a nested bundle (`Contents/Helpers/Diarchy Windows.app`, `dev.sebastiangmz.diarchy.windows`).
  A process of its own: a crash in video code never takes the menu bar app, KVM or the link with it. The main app starts it
  as a child, so macOS asks for and keeps permissions under the name "Diarchy". It is an accessory application, and a
  regular one (Dock, Command-Tab) while at least one Host window is open on the Mac.
- **Control channel**: JSON lines both ways (section 5).
- **Media channel**: binary messages both ways (section 6).
- Each has an SSH connection of its own: Diarchy resets the shared one after a wake and when the network changes, which would
  send every window home, and a large file on it would hold a picture back. `diarchy-ssh --own` is new: it chooses the route as
  always and connects without the shared connection.
- No port is opened and no firewall rule is needed on the Host. Everything runs as the user (ADR 0002).
- The feature is on when `DIARCHY_WINDOWS=1` (default 1). While Streaming runs it is suspended: every window goes home first.

### 4.1 Diarchy.app and the helper

JSON lines on the helper's standard input and output; the types are in `DiarchyCore/WindowsHelperProtocol.swift`.

- Diarchy.app sends `overview`, `give_back_all`, `suspend` (`reason`), `resume` and `settings` (`host_side`, `kvm`), as
  `{"do": "..."}`. The end of the input means: give everything back and exit.
- The helper sends its status after each change: `state` (`connecting`, `ready`, `locked`, `suspended`, `unavailable`), `message`,
  `taken`, `sent`, `can_record_screen`, `can_control`, `shortcut_problem`.
- Before Streaming starts, Diarchy.app sends `suspend` and waits for the state `suspended`, 5 s at most. After it, `resume`.
- The helper registers the shortcut of the overview itself. When it ends without being asked to, Diarchy.app starts it again after
  1, 2, 4 ... 60 s.

## 5. Control channel

One JSON object per line, UTF-8, no line longer than 8 MiB. The Mac sends requests `{"id": 7, "do": "take", ...}`. The Host
answers each one once, in any order: `{"id": 7, "ok": true, ...}` or
`{"id": 7, "ok": false, "error": {"code": "...", "message": "..."}}`. The Host also sends events: `{"event": "...", ...}`.
Unknown fields and unknown events are ignored. Both ends of the channel close it by closing their output.

Sizes and positions are logical pixels (points). `scale` is 1 or 2.

| Request | Fields | Answer |
|---|---|---|
| `hello` | `protocol` = 1, `screens`: `[{width, height, scale}]` | `protocol`, `agent_version`, `locked`, `streaming` |
| `take` | `address`, `width`, `height`, `scale` | `placement` |
| `resize` | `address`, `width`, `height`, `scale` | `placement` |
| `give` | `address` | |
| `jump` | `address` | |
| `thumbnails` | `width`, optional `addresses` | one `thumbnail` event per window, then the answer |
| `icon` | `class`, `size` | `png` (base64) |
| `ping` | | |

`hello` is the first request. The Mac sends another one on the open channel when its screens change. The Mac sends a `ping` every 3 s. After 12 s without a line the Host ends as if the Mac had
closed the channel.

Objects:

- `window`: `address`, `toplevel` (the capture identifier), `class`, `title`, `workspace` (name), `monitor`, `width`, `height`,
  `focused`, `terminal` (the shortcuts of section 8.3), `taken`.
- `placement`: `address`, `toplevel`, `output`, `x`, `y`, `width`, `height`, `scale`. `x`, `y` are positions in the Host's layout.
  The size is what the window really has: an application can refuse a small size.

| Event | Fields | When |
|---|---|---|
| `windows` | `windows`, `locked`, `streaming` | after `hello`, and after any change, at most every 100 ms |
| `thumbnail` | `address`, `jpeg` (base64), `width`, `height` | asked for |
| `opened` | `placement`, `window`, `parent` (address or null) | a new window appeared on the canvas: a dialog, or a second window. It is already placed |
| `gone` | `address`, `reason`: `closed` or `moved` | a taken window closed, or left the canvas by itself |
| `send` | `address` | the user pressed the Host's shortcut on that window |

Error codes: `usage`, `not_found`, `locked`, `streaming`, `no_session`, `hyprland`, `internal`.

## 6. Media channel

Messages: a header of 9 bytes, `size` (u32, bytes of the payload), `type` (u8, an ASCII letter), `stream` (u32), then the
payload. All numbers are big endian. A payload is at most 32 MiB. An unknown type is ignored.

The Mac chooses stream numbers, from 1 upward, and never uses one twice in a connection. Stream 0 is the connection.
`C` starts a stream whose pictures come from the Host, `S` one whose pictures come from the Mac. From then on the messages
are the same in both directions: **source** is the end where the application runs, **sink** the end that shows it.

| Type | Direction | Payload |
|---|---|---|
| `H` hello | both, first message, stream 0 | JSON: `protocol` = 1, `version` |
| `P` ping | both, stream 0 | u64 token |
| `p` pong | both, stream 0 | u64 token, u64 microseconds since the epoch |
| `C` capture | Mac to Host | JSON: a `placement` |
| `G` geometry | Mac to Host | JSON: a new `placement` of the same window. For a Mac window only `width`, `height` and `scale` count: it changed its size, and positions (`M`) are points of that size |
| `S` show | Mac to Host | JSON: `title`, `app`, `app_id`, `width`, `height`, `scale`, `terminal` |
| `X` close | both | JSON: `reason`. The stream is over; nothing more is sent on it |
| `V` video | source to sink | u32 sequence, u64 capture time in microseconds, u16 width, u16 height (pixels), u8 flags (bit 0: key frame), HEVC in Annex B form; a key frame carries VPS, SPS and PPS |
| `T` title | source to sink | UTF-8 |
| `U` cursor | Mac to Host | u8 kind: 0 hidden, 1 arrow, 2 picture. For 2: i16 hotspot x, i16 hotspot y, u16 width, u16 height (pixels), u8 scale, BGRA premultiplied |
| `A` acknowledge | sink to source | u32 sequence: the picture reached the decoder |
| `I` key frame | sink to source | empty: send a key frame |
| `M` pointer | sink to source | i32 x, i32 y, in 1/256 logical pixels from the window's top left corner |
| `L` pointer left | sink to source | empty |
| `B` button | sink to source | u16 evdev code (`BTN_LEFT` = 272), u8 pressed |
| `W` wheel | sink to source | i32 dx, i32 dy in 1/256 logical pixels, i16 steps x, i16 steps y (120 = one notch), u8 source: 0 wheel, 1 finger, 2 fingers lifted. Positive: right, down |
| `K` key | sink to source | u16 evdev code, u8 pressed |
| `N` locks | sink to source | u8: bit 0 caps lock, bit 1 num lock |
| `F` focus | sink to source | u8: 1 the sink's window has the keyboard, 0 it lost it |
| `Z` view size | sink to source | u16 width, u16 height in pixels: what the sink can show |

Rules:

- **Flow control.** A source has at most 2 pictures on the way (sent and not acknowledged). It never queues older pictures:
  when an acknowledgement arrives it sends the newest one. So a slow network lowers the frame rate and not the freshness.
- The sink acknowledges a picture when it hands it to its decoder, also when decoding failed. After a failure it sends `I`. While
  nobody can see its window it keeps the acknowledgements back, so the source stops sending.
- Each end sends a `P` every 2 s. An end that heard nothing for 10 s ends. When the channel ends, the Host's end releases
  every pressed key and button and closes its viewer windows.
- Keys are positions, not characters: the source's keyboard layout decides what they type, as with KVM.
- A key that is down repeats at the source, so a network that stops between press and release must not leave it down. While a key is
  down the sink sends a `P` every 300 ms; a source that heard nothing for 1 s releases the keys that are down, except the modifiers.
  The late release is ignored. Buttons stay as they are.

## 7. On the Host

### 7.1 `diarchy-windows`

A Python 3.11 program, standard library only, in `~/.local/bin`. Its code is the package `diarchy_host.windows`.

- `diarchy-windows control`: the control channel on stdin and stdout.
- `diarchy-windows media`: finds the Hyprland session and the GPU, and replaces itself with the engine.
- `diarchy-windows restore`: gives every window back and removes the canvases. For a crash, and by hand.

### 7.2 Canvas and placement

- Outputs `DIARCHY-W1` (scale 1) and `DIARCHY-W2` (scale 2), created with the first window that needs them, removed 5 s after
  the last one left. Size: the largest Mac screen of that scale from `hello`. 120 Hz. Position: right edge at x = -10, top at
  y = -10000 (W1) and -20000 (W2). The names must differ from `DIARCHY`, the output of Streaming: Omarchy remembers which
  workspaces belong to a name.
- `take`: refuse when the session is locked or Streaming runs. Write the window's state to the journal first (workspace,
  floating, position, size, fullscreen, pinned, group). Then: leave a group and fullscreen, float, no animation, move
  silently to the canvas's active workspace, resize, and place it so that its bottom right corner is 4 pixels from the bottom
  right of the canvas, without the reserved areas. In that corner menus unfold inside the window's picture. Windows overlap
  there; that does not matter for the capture.
- `give`: back to its workspace, tiled or floating as before, a floating one at its old place. Focus is not changed.
- `take` of a window that is already on the canvas is a `resize`. `give` of one that is not there succeeds.
- A window that asks for fullscreen on the canvas keeps its size and is told that it is fullscreen
  (`fullscreen_state` internal 0, client 2), so a video fills the window on the Mac.
- A window that opens on a canvas, in the workspace that the canvas had from the start, is placed the same way with its own size, and
  reported with `opened`. When the last real screen goes, Hyprland moves every workspace to the canvas; those windows are not new ones
  and stay untouched.
- X11 windows that do not take the keyboard (menus and tooltips) are neither listed nor placed: they work only on the Host's screen.
- A `give` that Hyprland refuses is tried again until it succeeds. At the end of the channel without a real screen the agent waits for one.
- The journal is `$XDG_RUNTIME_DIR/diarchy/windows.json`. When the control channel ends, every window goes back. A new
  `control` ends an older one and takes over its journal; windows that the Mac does not take again within 10 s go back.
- While a window is taken, `systemd-inhibit --what=idle` and `org.freedesktop.ScreenSaver` keep the Host from locking by itself.
- Hyprland takes Lua or the older syntax, depending on its configuration. Both are supported, as in `diarchy-display`.
- Shortcut on the Host: Super + Shift + H sends the focused window to the Mac. The agent binds it while the channel is open, only when
  that combination is free, binds it again after a configuration reload, and removes it at the end. It changes no file.

### 7.3 Engine

C, in `host/window-engine/`, one program `diarchy-window-engine`, built on the Host by its installer with the compiler and the
libraries that Omarchy has (`wayland`, `libva`, `ffmpeg`, `libxkbcommon`, `libdrm`). It writes only to the media channel and
stderr. Its sources are split by job; `engine.h` is the contract between them.

- **Capture**: `ext_image_copy_capture_v1` into surfaces of the video encoder, without a copy to main memory.
- **Encoder**: HEVC through VAAPI, 4:2:0, BT.709 limited range, no B frames, a key frame only at the start, after a size
  change and on `I`. Rate control: constant quality with a limit (`QVBR`), so that text is sharp at once and video does not fill
  the Wi-Fi.
- **Still windows**: after 3 pictures without a visible change (an encoded size below 64 bytes plus one for every 200 000 pixels)
  the next picture is encoded later, each time longer, up to 100 ms. Input for that window, or a changed picture, ends the waiting.
- **No pointer shapes**: Hyprland 0.57.2 gives only transparent images for them, so the engine sends no `U`.
- **Writing** happens in a thread of its own. A slow network never delays input.
- NVIDIA has no VAAPI encoder. When the session renders on it, the engine closes each stream with a reason that the Mac shows.

### 7.4 Input into a Host window

- One virtual keyboard with the Host's own layout and one virtual pointer per canvas.
- The Mac borrows the Host's pointer and focus. They go home with `F` 0, half a second after the last scrolling over a window that does
  not have the keyboard, and as soon as something else moves the pointer: KVM, or the Host's own mouse or touchpad. For that the engine
  asks for the position 20 times a second while they are borrowed. The next input from the Mac borrows them again.
- Before the first input of another window: focus it and raise it, through Hyprland's socket, in the same thread. So no click
  reaches the window below.
- The pointer stays at least 1 logical pixel inside the window's edges and never on the last column or row of the canvas.
- `F` 1: remember the window and the pointer position the Host had, focus this one. `F` 0: release all keys and buttons, and give
  both back, unless the user has moved to another window on the Host since.
- Keys that are down are released when the stream closes, the focus leaves or the channel ends.

### 7.5 A Mac window on the Host

- An `xdg_toplevel` with the application identifier `diarchy-mac-window` and the Mac window's title. For a Mac terminal the engine
  adds Hyprland's tag `terminal`, which Omarchy's copy and paste shortcuts look at.
- Pictures are decoded by VAAPI, converted to BGRA on the GPU, because Hyprland 0.57.2 shows NV12 buffers with wrong colours, and
  given to Hyprland without a copy to main memory. They keep their proportions; the rest is black.
- The engine reports the size in pixels with `Z`, so the Mac does not send more than the window can show.
- Closing the window on the Host sends `X`. It never closes the window on the Mac.

## 8. On the Mac

### 8.1 Host window

- An ordinary titled window, title of the Host window, subtitle "Host". Its content is the picture, drawn by an
  `AVSampleBufferDisplayLayer` as soon as it is decoded. The pointer is the Mac's own arrow.
- It opens at once with the last thumbnail, at the size of the Host window but not larger than the screen. When its size has
  been stable for 150 ms: `take`, then `C`. A later change of size: `resize`, then `G`; until the new picture arrives the old one
  is scaled.
- The close button gives the window back. It never closes the application. When the application closes its window, the Mac
  window closes.
- `opened` opens a window too, in front of its parent.
- When the connection is lost the picture is dimmed with "Reconnecting…", or "Unlock the host first" when the Host is back but locked.
  Then the window is taken again. A window that no longer exists closes.
- An application can make its window larger by itself. The Mac window follows, and the Host places the window again.

### 8.2 Overview

- Control-Command-O, or "Show All Windows" in the menu. A borderless panel over the screen with the pointer. Two areas side by side,
  the Host on the side where KVM has it, each with a grid of cards: picture, application icon, title. Windows are listed where
  they are *shown*, with a badge when they run on the other computer.
- Click or Return: go there and close. A Mac window: activate and raise it. A Host window on the Mac: its Mac window. A Host window
  on the Host: focus it there and move the pointer over (KVM on), or bring it to the Mac (KVM off).
- Drag to the other area: pass it. Each card also has a button for that.
- Typing filters by title and application. Arrow keys select. Escape closes.
- Pictures refresh about once a second while the panel is open. Nothing is captured while it is closed.
- Without the Screen Recording permission Mac windows appear with icon and application name. Without the permission to control
  applications a click activates the application only. The panel says what is missing and opens the right page of System Settings.

### 8.3 Shortcuts in a Host window

Command combinations become what Linux applications expect: Command + key is Control + key, and in a terminal Control + Shift + key.
Control, Shift and Option keep their meaning; the right Option key is AltGr. The combinations that belong to macOS stay with it:
Command-Q (closes all Host windows on the Mac, giving them back), Command-H, Command-M, Command-` and Command-Tab. Super is never
sent, so no shortcut of the Host's window manager can move the window away.

In a Mac window on the Host it is the other way round: Control + key becomes Command + key. In a terminal Control stays Control, and
Control + Shift + key becomes Command + key. Control + Tab stays as it is. Super becomes Command.

### 8.4 Mac window on the Host

- `ScreenCaptureKit` captures the one window, also when others cover it. `VideoToolbox` encodes HEVC with low latency.
- macOS ties a menu to a panel but not to an ordinary window. While a menu of the application lies on the window, the application
  is captured inside the window's frame, without its other windows, and clicks on the menu go to the menu. What reaches out of the
  window is cut off.
- **The card.** macOS has no way to hide a window that goes on drawing: a minimised one stands still, and one moved off the screen
  opens its menus where the Host does not see them. So a panel lies directly over the window and follows its place, size and order
  30 times a second. It is not opaque, because an application under an opaque window is told that nobody sees it. For half a second
  around the moment the Host brings the window to the front it floats over everything, and also while a window manager shows a
  copy of the window (HyprMac does for a floating window under a tile). Its button stops sending and activates the window. When the
  Host has been gone for 3 s the card leaves until it is back. Menus open over the card, so they show on the Mac too.
- Before the first input: activate the application and raise the window. Then post events to its process only. An application that
  takes longer than 1 s to answer gets no input for the next second. The first question is asked when the window is sent.
- A key that stays down repeats with the user's repeat delay and rate, because posted events do not repeat by themselves.
- Needs Screen Recording and the permission to control applications: Accessibility until macOS 26, Device Control and Data Access in
  27.0, System & App Protection Override since 27.3, there with Bypass System Protections, because with chosen applications only
  macOS is reported to refuse posted events (not measured here; `send` asks for it). The private functions that name a window to macOS are looked up when the program runs;
  on a macOS without them sending is refused with a message.
- Not possible from the Host: moving the window by its title bar, and an alert that blocks the whole application.
- After a lost connection the window goes over again.

## 9. Failures

| Situation | What happens |
|---|---|
| The Mac sleeps, or Wi-Fi drops | Within 12 s the Host gives its windows back. When the Mac is back, it takes them again |
| Diarchy or the helper crashes | The channels end; the same as above |
| The engine crashes | The windows stay on the canvas; the Mac starts it again and asks for key frames |
| Hyprland reloads its configuration | Properties and the shortcut are set again |
| The Host is locked | `take` answers `locked`. The Mac says "Unlock the host first" |
| Streaming starts | Every window goes home first; until it ends the overview shows only what is there |
| The Host has an older Diarchy | The Mac says that the Host is out of date and where to update it |
| The lid of the Host closes | Hyprland keeps the canvas. The windows on the Mac go on |

## 10. Security

- Both channels are SSH sessions with the pinned host key. The engine and the agent open no socket that others can reach.
- The Mac decides which windows are shared. Input from the Host reaches a Mac window only through a stream that the Mac opened with
  `S`, and only that window's process.
- Pictures are never written to disk or to a log. Titles are not logged.

## 11. Tests

- `DiarchyWindowsCore` holds everything that needs no window or GPU, with Swift tests.
- The agent has Python tests with a fake `hyprctl`, as `tests/test_display.py`, which run on macOS and in CI.
- `tests/lab/lab` starts an isolated Hyprland on the Host. The engine and the agent have tests that run in it
  (`tests/lab/*.py`); CI does not run them.
