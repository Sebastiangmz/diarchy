# Install Diarchy

Diarchy has two parts: a menu-bar app on an Apple Silicon Mac (macOS 14 or later) and a host agent on an Omarchy
machine (Arch Linux with Hyprland). You need both.

The beta app is ad-hoc signed and not notarized, because there is no paid Apple developer account.
macOS shows a Gatekeeper warning on the first start. This page shows how to open it safely.

Requirement on the Mac: Apple Command Line Tools. If they are missing, run `xcode-select --install`.

Host limits of this beta: x86_64 only (the pinned Sunshine and Lan Mouse builds are x86_64), a Wayland Hyprland session,
and a user account with `systemd --user`. No step of the installers uses `sudo`. When a step needs it, the host agent
prints the command and you run it ([ADR 0002](adr/0002-no-sudo-required-actions.md)).

## a. Download the release (recommended)

1. Download the release files from <https://github.com/Sebastiangmz/diarchy/releases>. Use the browser, or the GitHub CLI:

   ```sh
   cd ~/Downloads
   gh release download v0.1.0-beta.1 --repo Sebastiangmz/diarchy --pattern 'Diarchy-*.zip' --pattern SHA256SUMS
   ```

2. Check the SHA-256 sum. Run it in the folder that holds both files. Each line must say `OK`.

   ```sh
   shasum -a 256 -c SHA256SUMS
   ```

   If a line says `FAILED`, delete the files and download them again. Do not open the app.

3. Open the zip in Finder. Double-click `Diarchy-v0.1.0-beta.1.zip`. Then drag `Diarchy.app` to the Applications folder in Finder.

4. Open `Diarchy.app` the first time. macOS blocks it because it is not notarized. Do these steps:
   1. Open System Settings, then Privacy & Security.
   2. Scroll to the message about Diarchy and click "Open Anyway". Confirm with your password or Touch ID.

   macOS 15 and later have no "Open" button in the first dialog. Use "Open Anyway".
   macOS asks only once for each downloaded version.

5. Alternative to step 4, for users who checked the SHA-256 sum: remove the quarantine flag from this one app.

   ```sh
   xattr -dr com.apple.quarantine /Applications/Diarchy.app
   ```

   Do not turn off Gatekeeper for the whole Mac. Do not use this command on other files.

Diarchy appears in the menu bar. Open it and follow the setup checklist. The checklist installs the Mac tools, pairs SSH,
and installs the host agent over SSH (see section c).

Known limitation: the app can run from an App Translocation path if you moved it with Terminal. Move it with Finder instead.

## b. Build from source

Requirements: Xcode or the Swift 6 toolchain, and the macOS command line tools.

```sh
git clone https://github.com/Sebastiangmz/diarchy.git
cd diarchy
app/scripts/build-app.sh
```

The script builds a release app for arm64, ad-hoc signs it, and prints the path: `app/build/Diarchy.app`.
Copy it to `/Applications`. To copy it to `~/Applications` and register it, run `app/scripts/build-app.sh --install`.
An app that you build on your own Mac does not carry the quarantine flag, so Gatekeeper does not block it.

## c. Set up the Omarchy host

The app does these steps for you in the setup checklist. This section shows them for manual use.

1. On the host, make sure SSH works and you know the user name and an address of the host (for example `192.0.2.10`).
   The host needs `python3`, `curl`, `sha256sum`, `jq`, `socat`, `openssl`, `systemctl` and `hyprctl`.
2. On the Mac, create or choose an SSH key and copy it to the host:

   ```sh
   ssh-copy-id -p 22 -i ~/.ssh/id_ed25519.pub user@192.0.2.10
   ```

   Compare the host key fingerprint with the one on the host (`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`)
   before you accept it.
3. The app writes `~/.config/diarchy/diarchy.conf` on the Mac. Use Settings, then Connection, to set the user, address and port.
4. Install the host agent. On the host, from a clone of this repository:

   ```sh
   git clone https://github.com/Sebastiangmz/diarchy.git
   bash diarchy/host/install-host.sh --with-streaming
   ```

   Leave out `--with-streaming` if you want KVM, clipboard and files only. The installer does this:
   - installs the agent in `~/.local/share/diarchy/agent` and `~/.local/bin/diarchy-host`;
   - runs `diarchy-host probe` and stops if the platform is not supported or a required action is pending;
   - installs Lan Mouse 0.11.0, with a pinned SHA-256 check, and the clipboard and file tools;
   - builds `diarchy-files` and runs it as the `diarchy-files` user service, for dragging files between the computers;
   - removes the file portal of an older Diarchy;
   - with `--with-streaming`, or when Diarchy already installed Streaming on this host, installs or upgrades Sunshine and
     the `diarchy-sunshine` and `diarchy-display` user units.
5. Run the commands that `diarchy-host probe` prints for pending steps, if any. Typical ones are a udev rule for
   `/dev/uinput` and a logind drop-in so closing the lid does not suspend a laptop host. Read each command before you run it.
6. Check the host. Run `~/.local/bin/diarchy-kvm-host-doctor` (installed in all cases). `~/.local/bin/diarchy-host-doctor <mac-address>`
   exists only after you install with `--with-streaming`.
7. Pair KVM and Streaming from the app. KVM pairing exchanges the Lan Mouse certificate fingerprint.
   Streaming pairing uses a PIN in Moonlight.

Install notes:
- The installer refuses to install or upgrade Streaming while it runs, before it changes anything. Stop Streaming first
  (`diarchy-host stream stop`).
- If a run does not finish, `diarchy-host version` ends in `+incomplete` and the app offers the install again.
- If the installer replaces `~/.local/bin/sunshine`, `~/.config/sunshine/apps.json` or `~/.local/bin/lan-mouse`, it first saves a
  copy named `<file>.diarchy-backup-<UTC stamp>`.
- Streaming needs Sunshine's ports: TCP 47984, 47989, 47990, 48010 and UDP 47998-48000. They lie in Linux's default range
  for outgoing connections, so another program can get one and Streaming then fails to start. The probe step
  `reserve-stream-ports` prints a command (needs root) that reserves them once, also after a reboot.
- Wi-Fi power saving on the host can lose the audio packets of a stream (seen with an Intel AX211). The probe step
  `wifi-power-save` prints a command that turns it off for the current network, without root; it costs a little battery.
- `install-host.sh` stops and removes units, commands and folders of the old `homelab-*` install. The app does this for you.
  The Mac installer removes old `homelab-*` commands and old Home Lab apps in the same way.
- One host can pair with more than one Mac. A new authorization keeps the earlier ones. To remove a Mac, see
  "Remove an old Mac from the host" in [uninstall.md](uninstall.md). Clipboard and files work with one Mac at a time for each
  user account on the host: the Mac that connects last takes them over.

On the Mac, the setup checklist also runs `client/install-lan-mouse.sh` (Lan Mouse app), `client/install-clipboard-file-transfer.sh`
(the clipboard link and Diarchy Drop; it removes the File Portal of an older Diarchy) and, for Streaming,
`client/install.sh` (Moonlight 6.2.0).
Copied text and images cross in both directions in every mode; items that a password manager marks as secret do not.
Grant Accessibility to Lan Mouse in System Settings, then Privacy & Security, when the checklist asks for it.

## Dragging files

The host installer builds `diarchy-files` with a C compiler, pkg-config, wayland and fuse3. It needs `/dev/fuse` and
`fusermount3`, not root. If a package is missing or the build fails, the rest of Diarchy is installed as usual. The probe
then names the packages to install, or the file that holds the end of the build's output. Run the command, then install
on the host again. `diarchy-host probe` also says whether files can be dragged and why not.

The service `diarchy-files` runs with the graphical session. It keeps files that are on their way below
`~/.cache/diarchy`, and shows them to programs through a read-only mount, `~/.cache/diarchy/files`.

On the Mac, Diarchy Windows does this part; there is nothing else to install. It runs when the clipboard and file link is
on. Without Accessibility for Diarchy (see below), a dragged file cannot be carried over the edge: let go at the edge,
and it goes to the `Drop` folder of the other computer.

## Window passing

The host installer also installs `diarchy-windows` and builds the window engine (`diarchy-window-engine`) with the
compiler and libraries that Omarchy has: a C compiler, pkg-config, wayland, wayland-protocols, ffmpeg, libva, libdrm
and libxkbcommon. If a package is missing or the build fails, the rest of Diarchy is installed as usual. The probe
then names the packages to install, and Settings › Screens shows the command. Run it, then install on the host again.
`diarchy-host probe` also says whether the feature can work and why not.

On the Mac, the app contains Diarchy Windows (`Diarchy.app/Contents/Helpers/Diarchy Windows.app`); there is nothing
else to install. It starts once the Mac components are installed and the host key is confirmed. To show or control
Mac windows from the host, allow Diarchy under System Settings, then Privacy & Security, in Screen & System Audio
Recording and in Accessibility. Settings › Screens shows a button for each permission that is missing. After you allow
Screen Recording, quit Diarchy and open it again.

Since macOS 27.3 the second one is called System & App Protection Override, and macOS does not ask by itself. Press the
button in Settings › Screens, then **+** on the page that opens, choose Diarchy under Recently Requested, then **Bypass System
Protections**. It gives Diarchy control of all your apps. With **Choose Apps** the clicks and keys that
come from the host may not arrive.

The app is ad-hoc signed, so macOS may not keep these permissions across versions. If a permission shows as allowed
but the feature says it is off, remove Diarchy from that list and allow it again.

`DIARCHY_WINDOWS=0` in `~/.config/diarchy/diarchy.conf`, or the switch in Settings › Screens, turns the feature off.

## d. Tailscale (optional)

Diarchy works on a LAN. Tailscale adds a route that works from another network.

1. Install Tailscale on the Mac and on the host, and sign in on both. Diarchy does not install Tailscale.
2. In Diarchy Settings, Connection, set the Tailscale address of the host (for example `100.64.0.10`) next to the LAN address.
   Diarchy tries the LAN address first and then the Tailscale address.
   Some Wi-Fi networks lose the voice traffic class, which Moonlight uses for audio; a stream over such a LAN ends after
   a few seconds. Streaming then uses the Tailscale address. `diarchy-stream --diagnose` shows `reason=voice-class-lost`.
3. On a host with `ufw`, allow Lan Mouse on the Tailscale interface. The probe prints the exact command.
   It opens UDP port 4242 to every device in your tailnet. Lan Mouse still needs the paired certificate.

## Next

- Uninstall: [uninstall.md](uninstall.md).
- Something does not work? Open a [bug report](https://github.com/Sebastiangmz/diarchy/issues/new?template=bug.yml).
- It works? Send a [hardware report](https://github.com/Sebastiangmz/diarchy/issues/new?template=hardware-report.yml).
