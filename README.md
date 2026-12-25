<h1 align="center"><img src="docs/media/diarchy-icon.png" width="72" height="72" align="absmiddle" alt="Diarchy icon"> Diarchy</h1>

<p align="center"><b>Run your Omarchy box from your Mac.</b></p>

Diarchy is a menu-bar app for Apple Silicon Macs. It controls an Omarchy machine (Arch Linux with Hyprland) over SSH.
You pick one mode from the menu bar: share your Mac keyboard and mouse with the host, or stream the host screen to
your Mac. Clipboard and file transfer work between both machines in every mode, also in Off. Single windows pass
from one machine to the other.

Status: public beta (0.4.0-beta.1)

https://github.com/user-attachments/assets/13ec6116-87d8-4d8c-829c-4990e3447503

The film is 90 seconds, with English narration and captions on screen. The narration is an AI voice. It shows what
Diarchy does and what we measured on one pair of test machines. This player uses a small copy (9 MB). Watch the
[full-quality version](https://sebastiangmz.github.io/diarchy/) (24 MB) on the film page.

## What it does

- **Off, KVM or Streaming.** One switch in the menu bar.
  - **KVM** uses [Lan Mouse](https://github.com/feschber/lan-mouse). Your Mac keyboard and mouse move across to the host.
  - **Streaming** uses [Sunshine](https://github.com/LizardByte/Sunshine) on the host and
    [Moonlight](https://github.com/moonlight-stream/moonlight-qt) on the Mac.
    It can open in a window or in full screen, with the sound of the host, in H.264, HEVC or AV1.
- **Clipboard.** Text (up to 1 MB) and images (up to 20 MB) copied on one machine can be pasted on the other. Items that
  a password manager marks as secret stay on the Mac. One switch in the menu turns clipboard and files off.
- **Files by drag and drop.** Drag a file over the edge of the screen and drop it on the other computer. See
  [Dragging files between both computers](#dragging-files-between-both-computers).
- **LAN or Tailscale.** Diarchy uses the local network when it can and your Tailscale network otherwise. It finds the
  host again when its LAN address changes.
- **Virtual display.** The stream can use a display with the size of your Mac. Your windows move to it when you connect
  and return to the host's screen when you leave; meanwhile the host's own screen shows an empty desktop. To see the same
  on both machines, set **Stream Output** to **Automatic**. A laptop host can stream with the lid closed.
- **Host panel.** The menu shows how the host is doing and opens a terminal on it.
- **Windows of both computers.** One view shows every window of the Mac and the host; pass any of them to the other
  side. See [Windows of both computers](#windows-of-both-computers).

## Dragging files between both computers

Take a file on one computer, push it over the edge of the screen where the other computer is, without letting go, and
drop it where you want it: in a folder, a browser page, a chat. It works in both directions, and it is always a copy.

- **With KVM on** the file stays on your pointer while it crosses. If you pushed it against the edge by accident, take it
  back over the edge.
- **Let go at the edge itself** and it goes to the `Drop` folder of the other computer: `~/Drop/from-mac` on the host,
  `~/Drop/from-host` on the Mac. This also happens when a file cannot be carried over, and it works with KVM off. Then,
  on the host and with its own mouse, drop it on the middle of the edge.
- While files are on the way, the menu shows how far they are and has a **Stop** button. A notice says when files went
  to `Drop`, when something was left out and when a transfer failed.

To carry files over the edge, the Mac needs Accessibility for Diarchy (see [Permissions](#permissions)). The host runs a
small service, `diarchy-files`, that the host installer builds; `diarchy-host probe` says when it cannot.

Limits:

- You cannot drag files into a passed window.
- Files that a program only promises, such as a picture dragged out of a web page or out of Photos, do not cross.
- On the Mac, only Finder takes a file that is still arriving. Dropped in a browser or a chat before that, it goes to
  `~/Drop/from-host` and a notice says so; drag it from there.
- Symbolic links are left out. Nothing is moved: the original stays.
- A transfer fails as a whole when the connection is lost or when one of its files cannot be read; drag the files again.
- One drag carries at most 1000 items and 100 000 files and folders, and the computer that gets them keeps 512 MB free.

## Windows of both computers

Press **Control-Command-O** (⌃⌘O), or choose **Show All Windows** in the menu. A full-screen view shows a live picture
of every window: the Mac's on one side, the host's on the side where KVM has it. Click a window to go to it. Drag it
to the other side, or use its button, to pass it. Type to filter, use the arrow keys to select, press Escape to close.

A passed window keeps running where it was opened. Only its picture crosses, and your pointer, keys and scrolling
cross back, all over SSH. So the application does not have to exist on both computers.

- **A host window on the Mac** is a normal Mac window: resize it, tile it, close it. Closing it gives it back to the
  host; it never closes the application. Dialogs and new windows of that application open on the Mac too.
- **A Mac window on the host** is a normal window of the host's desktop. On the Mac a card lies in its place, with a
  **Bring Back** button; its menus show on both.
- **On the host,** Super + Shift + H sends the focused window to the Mac, when nothing else uses that shortcut.
- **Give All Windows Back** in the menu returns everything. So does quitting Diarchy, a sleeping Mac or a lost
  network: the host takes its windows back within seconds, and the Mac takes them again when it returns.

### Shortcuts in a passed window

| Where | Keys |
|---|---|
| Host window on the Mac | Command works like Control on Linux (⌘C, ⌘V, ⌘T). ⌘W closes the tab or window in the host application. In a terminal, Command + key is Control + Shift + key. Right Option is AltGr |
| Stays with macOS there | ⌘Q (gives every window back), ⌘H, ⌘M, ⌘` and ⌘Tab. Super is never sent |
| Mac window on the host | Control works like Command. In a terminal, Control stays Control and Control + Shift + key is Command + key. Super is Command |

### Permissions

macOS asks for these under the name Diarchy, and for Screen Recording again from time to time. Host windows on the Mac need
none of them.

| Permission | Why | Without it |
|---|---|---|
| Screen Recording | pictures of Mac windows, and showing them on the host | the view lists Mac windows by icon and application name |
| Accessibility (since macOS 27.3: System & App Protection Override) | clicking and typing into a Mac window from the host; taking the pointer to a host window; carrying a dragged file over the edge | a click only activates the application, the pointer stays on the Mac, and a dragged file only reaches the `Drop` folder |

### What it does not do

- Sound: it plays where the application runs.
- Dragging a window over the screen edge, or dragging files into a passed window.
- A menu of a Mac window that reaches out of the window is cut off on the host.
- The shape of the pointer in a host window: it is always the arrow.
- Moving a Mac window by its title bar from the host, or answering an alert that blocks its whole application.
- Menus and tooltips of X11 applications: they work only on the host's own screen.
- More than one Mac at a time.
- Windows and Streaming together: starting Streaming brings every window home first.
- A host whose desktop renders on an NVIDIA card (no VA-API encoder).

Switch it off in Settings › Screens › Windows.

## How it works

```mermaid
flowchart LR
  App["Diarchy (Mac app)"] -->|SSH| Host["diarchy-host (Omarchy)"]
  Host --> LM["Lan Mouse"]
  Host --> SS["Sunshine"]
  Host --> Files["diarchy-files"]
  LM -.->|keyboard and mouse| MacLM["Lan Mouse (Mac)"]
  SS -.->|video| ML["Moonlight (Mac)"]
  App --> MacLM
  App --> ML
  App -->|SSH| Files
```

The app runs the `diarchy-host` command on the host over SSH. The host command starts and stops Lan Mouse and
Sunshine. The Mac keeps its settings in `~/.config/diarchy/diarchy.conf`. The host has no `diarchy.conf`. The app
never runs commands as root. When a step needs root, it shows the command for you to run.

For windows and dragged files, the app starts its helper, Diarchy Windows. It runs `diarchy-windows` on the host over
two SSH sessions, one that places the windows and one that carries their pictures and your input, and reaches
`diarchy-files` over a third. No port is opened.

## Requirements

- An Apple Silicon Mac with macOS 14 or later.
- Apple Command Line Tools on the Mac. Run `xcode-select --install`.
- An Omarchy host (Arch Linux with Hyprland), x86_64.
- SSH access to the host with a key, not a password.
- The Mac and the host on the same local network, or both on the same Tailscale network.

## Install

The app is ad-hoc signed and not notarized. There is no paid Apple Developer account behind it. macOS will warn you
the first time you open it.

1. Download the latest zip and `SHA256SUMS` from the [Releases](https://github.com/Sebastiangmz/diarchy/releases) page.
2. Check the file: `shasum -a 256 -c SHA256SUMS`.
3. Open the zip in Finder. Drag `Diarchy.app` to the Applications folder in Finder.
4. Open `Diarchy.app`. macOS refuses the first time. Open System Settings > Privacy & Security, find the message
   about Diarchy and click "Open Anyway".

Full steps, build from source and the terminal alternative are in [docs/install.md](docs/install.md).

## First run

The app shows a setup checklist with eight steps. Each step must pass before the next one runs.

1. **Mac components.** The app installs Lan Mouse on the Mac (pinned version, SHA-256 checked). Moonlight installs
   later, from the Streaming tab.
2. **Configuration.** Enter the host address (LAN, and optionally Tailscale), the SSH user and port, and the SSH key.
3. **Host key.** The app shows the fingerprint of the host SSH key. Compare it with the fingerprint on the host,
   then confirm. The app pins the key.
4. **SSH.** Install your key on the host. The app shows an `ssh-copy-id` command for you to run.
5. **Host agent.** The app installs `diarchy-host` on the host.
6. **Platform.** The host must report Arch Linux with Hyprland.
7. **Required actions.** The host lists steps that need root, such as a udev rule or a firewall rule. Run them yourself.
8. **Pairing.** The app starts Lan Mouse on the Mac, reads its certificate fingerprint and authorizes it on the host.
   For Streaming, Moonlight pairs with Sunshine with a PIN.

When all eight steps pass, pick a mode in the menu bar. KVM needs the Accessibility permission for Lan Mouse on the Mac.

## Compatibility

| Host | GPU | Mac | macOS | KVM | Clipboard and files | Streaming | Lid closed | Evidence |
|---|---|---|---|---|---|---|---|---|
| MSI Cyborg 15 (Omarchy) | Intel iGPU + NVIDIA dGPU | MacBook Pro, M-series | 14 or later | works | works | works | works | maintainer |
| MSI Cyborg 15 (Omarchy) | Intel iGPU + NVIDIA dGPU | MacBook Air, M5 | 27.3 | works | works | works | untested | maintainer |

The source is [docs/compat/matrix.yml](docs/compat/matrix.yml). A missing row means unknown, not unsupported.
Send a row with the [hardware report form](.github/ISSUE_TEMPLATE/hardware-report.yml).

## Known limitations

**Tested with one host only:** an Omarchy laptop (Intel iGPU and NVIDIA dGPU, hybrid), and the Macs in the table above.
Everything else is untested, not supported. If it works for you, or does not, send a hardware report. That is the
most useful help right now.

What is most likely to break, and why:

- **GPU and video encoding.** The host chooses NVENC when the GPU that renders the captured screen runs the `nvidia`
  driver, and VA-API otherwise. Other Intel or AMD GPUs, NVIDIA-only desktops and other hybrid laptops are not tested.
  There is no software-encoding fallback. If no hardware encoder is found, streaming refuses to start.
- **Window passing** is new and was built on the hardware of the table above (Intel GPU on the host). It needs a
  VA-API HEVC encoder on the host and builds a small engine there with Omarchy's compiler and libraries.
- **Monitors.** The default capture output is the internal panel (for example `eDP-1`) or the virtual `DIARCHY`
  output. Desktops with outputs such as `DP-1` or `HDMI-A-1` are not tested. Set the stream output in Settings.
- **Host system.** Omarchy (Arch Linux with Hyprland), x86_64 only. Omarchy and Hyprland change fast. Diarchy pins
  Lan Mouse, Sunshine and Moonlight versions. Newer Omarchy releases than the one in the matrix are not tested.
- **Sunshine runs as an AppImage.** The limits of the upstream AppImage apply: no KMS capture, and possible frame
  drops under heavy GPU load.
- **Lid and power.** Closing the lid suspends the host unless you apply the logind change that the app suggests.
- **Network.** Wi-Fi and Tailscale streaming were tried on one network. Expect latency differences. Wi-Fi power saving on
  the host can break the audio of a stream over the LAN; the checklist then shows a command that turns it off.
- **Several Macs.** More than one Mac can pair with a host, but clipboard and files work with one Mac at a time: the Mac
  that connects last takes them over.
- **Mac side.** Apple Silicon with macOS 14 or later. The app is not notarized, and Lan Mouse needs the Accessibility
  permission. Other Mac models and macOS versions are untested.
- **App Translocation.** The app can run from an App Translocation path if you moved it with Terminal.
  Move it with Finder instead.
- **No root, by design.** The app never runs `sudo`. Steps that need root are shown as commands for you to run.

Before you file a bug, copy the compatibility report from the app and attach it. Do not report problems with
Diarchy to Sunshine, Lan Mouse, Moonlight, Omarchy or Hyprland unless you can reproduce them without Diarchy.

Diarchy installs third-party GPL programs under `~/.local` and user-level systemd units. It does not need root.

## Security

- **SSH host key: pinned by you.** Diarchy connects with `StrictHostKeyChecking=yes`. You compare the host key
  fingerprint with the one on the host and confirm it. The app then pins the key in `~/.config/diarchy/known_hosts`.
  A changed key is refused. Diarchy does not use `~/.ssh/known_hosts`.
- **Firewall rule for Tailscale.** The suggested rule is `ufw allow in on tailscale0 to any port 4242 proto udp`. It
  opens UDP 4242 to every peer in your tailnet. Lan Mouse still needs a pinned certificate fingerprint, so a peer
  can only reach the encrypted handshake. You can narrow the rule to the Mac's Tailscale address.
- **Paired Macs stay authorized.** The host keeps the Lan Mouse certificate fingerprint of every Mac that you paired.
  It never removes one by itself. Remove entries of old Macs as [docs/uninstall.md](docs/uninstall.md) describes.
- The app is not notarized. Check the SHA-256 of every download. Never disable Gatekeeper for Diarchy.

To report a vulnerability, read [SECURITY.md](SECURITY.md).

## Uninstall

See [docs/uninstall.md](docs/uninstall.md).

## How to help

- Send a [hardware report](.github/ISSUE_TEMPLATE/hardware-report.yml). Positive reports help as much as bugs.
- Read [CONTRIBUTING.md](CONTRIBUTING.md) for bug reports, code and the code of conduct
  ([CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)).

## Credits and license

Diarchy builds on [Lan Mouse](https://github.com/feschber/lan-mouse), [Sunshine](https://github.com/LizardByte/Sunshine),
[Moonlight](https://github.com/moonlight-stream/moonlight-qt), [Tailscale](https://tailscale.com) and
[MenuBarExtraAccess](https://github.com/orchetect/MenuBarExtraAccess). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

Diarchy is not affiliated with Omarchy, Hyprland, Sunshine, Moonlight, Lan Mouse or Tailscale.

Diarchy is released under the [MIT license](LICENSE). Copyright (c) 2026 Sebastiangmz.
