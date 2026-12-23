# 0003 — Windows travel as pictures over SSH

**Status:** Accepted (2026-12-23)

## Context

The user wants to see the windows of the Mac and of the Host together and to use any of them on either computer. The
two systems share no window protocol, and most applications exist on only one of them.

## Decision

A passed window keeps running where it was opened. The machine that runs it captures that one window, encodes it as
HEVC in hardware and sends the pictures to the other, which shows them in a window of its own and sends the pointer,
keys and scrolling back.

Everything travels over SSH with the pinned host key, on two connections of their own: JSON lines that place windows, and
binary messages with pictures and input. So a file or a large clipboard image does not hold a picture back, and a reset of
the shared connection does not send the windows home. On the Mac a helper process of the app does the work; on the Host a Python agent places windows on a
hidden output (the canvas) and a C engine, built there, captures, encodes, decodes and handles input.

## Alternatives considered

- **Forward the display protocol (waypipe, X forwarding):** macOS has neither Wayland nor the Host's applications'
  toolkits underneath, and nothing forwards a Mac window.
- **A screen-sharing server (VNC, RDP, a second Sunshine):** shows screens rather than windows, and needs an open port
  and a firewall rule on the Host.
- **Run the application on the other machine:** needs it installed on both, with its data.

## Consequences

- No port is opened on either machine and nothing runs as root (ADR 0002).
- SSH runs over TCP. A source keeps at most two pictures on the way, so a slow network lowers the frame rate, not the
  freshness.
- The Host needs a VA-API HEVC encoder and a compiler at install time.
- Sound does not travel.
- Streaming and passed windows never run together: Sunshine needs a layout the canvas would disturb.
