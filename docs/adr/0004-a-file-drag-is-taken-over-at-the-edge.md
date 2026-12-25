# 0004 — A file drag is taken over at the edge

**Status:** Accepted (2026-12-23)

## Context

The user wants to drag a file from one computer and drop it anywhere on the other. KVM moves a pointer and keys, not the drag of
a desktop, and Lan Mouse does not cross while the Mac reports a dragged button. The edge portals only took files into a fixed folder.

## Decision

At the edge Diarchy ends the drag on the first computer, moves the pointer over and starts a new drag on the second one, while the
hand still holds the button. The files travel meanwhile over an SSH connection of their own. On the Host they appear at once in a
read-only FUSE mount whose reads wait for the bytes; on the Mac they are file promises. Letting go at the edge puts them into `Drop`.

## Alternatives considered

- **Keep the portals and make them visible:** simple, but every file has to be moved a second time by hand.
- **Mount the other computer's disk (SSHFS):** needs a kernel extension or an extra program on the Mac, and offers originals, which file
  managers move or delete.
- **Copy first, start the drag when everything has arrived:** no FUSE, but the hand waits at the edge for a large file.
- **Change Lan Mouse so that it carries drags:** it is GPL and a separate program that Diarchy only installs.

## Consequences

- The Host needs `fuse3` and builds one more program at install time.
- The Mac's part needs the Accessibility permission. Without it only the edge itself takes files.
- A drag can only be carried by the Mac's hand, because KVM works in that direction only.
- It relies on Hyprland accepting a drag without a press. If that changes, files fall back to `Drop`.
