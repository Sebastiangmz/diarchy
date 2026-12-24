# Third-party notices

Diarchy is released under the [MIT license](LICENSE). It uses the programs below. Diarchy does not copy code or
assets from them. It runs them as separate programs. The only third-party files in this repository are the three Wayland
protocol descriptions listed at the end.

The Diarchy installers download Lan Mouse and Sunshine from the official upstream releases. Each download is pinned
by version and checked against a SHA-256 value before use. The Mac installer also downloads Moonlight from the
official release with the same pin. Diarchy does not host or redistribute these files.

Diarchy does not bundle Moonlight or Tailscale. The user installs Tailscale. Diarchy does not install it.

## Lan Mouse

- Use: shares keyboard and mouse between the Mac and the Omarchy host (KVM mode).
- Upstream: https://github.com/feschber/lan-mouse
- License: GPL-3.0
- Pinned version: 0.11.0 (Mac and host installers).

## Sunshine

- Use: game-stream host that captures the Omarchy screen (Streaming mode).
- Upstream: https://github.com/LizardByte/Sunshine
- License: GPL-3.0
- Pinned version: 2026.914.233613 (host installer, AppImage).

## Moonlight

- Use: client on the Mac that shows the stream from Sunshine (Streaming mode).
- Upstream: https://github.com/moonlight-stream/moonlight-qt
- License: GPL-3.0
- Pinned version: 6.2.0 (Mac installer). Diarchy does not bundle it.

## Tailscale

- Use: optional route between the Mac and the host outside the local network.
- Upstream: https://github.com/tailscale/tailscale
- License: BSD-3-Clause (open-source client).
- Diarchy does not bundle or install Tailscale. The user installs and signs in to it.

## MenuBarExtraAccess

- Use: Swift package linked into the Mac app. It gives access to the menu-bar item window.
- Upstream: https://github.com/orchetect/MenuBarExtraAccess
- License: MIT
- Version: 1.3.1 (pinned in `app/Package.resolved`).

## Wayland protocol descriptions

The window engine and the file service are compiled from protocol files that are copied into
`host/window-engine/protocols/` and `host/files/protocols/`. Each file carries its own copyright and permission notice.

- `virtual-keyboard-unstable-v1.xml`: Copyright (C) 2008-2011 Kristian Høgsberg, 2010-2013 Intel Corporation,
  2012-2013 Collabora, Ltd., 2018 Purism SPC. Upstream: https://gitlab.freedesktop.org/wlroots/wlroots
- `wlr-virtual-pointer-unstable-v1.xml`: Copyright (C) 2019 Josef Gajdusek.
  Upstream: https://gitlab.freedesktop.org/wlroots/wlr-protocols
- `wlr-layer-shell-unstable-v1.xml`: Copyright (C) 2017 Drew DeVault.
  Upstream: https://gitlab.freedesktop.org/wlroots/wlr-protocols

The engine and the file service are built on your host and link the libraries that are installed there: Wayland,
FFmpeg, libva, libdrm, libxkbcommon and libfuse 3. Diarchy does not ship or redistribute them.

## Not affiliated

Diarchy is not affiliated with Omarchy, Hyprland, Sunshine, Moonlight, Lan Mouse or Tailscale. These names belong
to their owners. Diarchy uses them only to say which programs it works with.
