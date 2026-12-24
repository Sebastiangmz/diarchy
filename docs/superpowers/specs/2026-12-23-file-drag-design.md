# Dragging files between both computers: design

Status: accepted for implementation, 2026-12-23. Branch `feat/file-drag`, on top of `main` (0.3.0-beta.1).
Replaces `2026-07-29-edge-file-portal-design.md`.

## 1. Goal

The user takes a file on one computer, pushes it over the edge of the screen without letting go, and drops it where he wants
on the other one: in a folder, in a browser page, in a chat. It works in both directions, and it is always a copy.

- **Carried over** (KVM on): as above. The hand is the one that KVM moves, the Mac's.
- **Left at the edge** (every mode): the user lets go at the edge itself. The files go to the `Drop` folder of the other computer.
  It is also what happens when a carry cannot be finished.

Not in this version: files dragged into a passed window, files that a program only promises (a picture dragged out of a web page or
out of Photos), symbolic links, moving instead of copying, going on with a transfer after the connection was lost.

## 2. Words

- **Hand**: the physical mouse or trackpad of the Mac. **Edge**: the side of a screen where the other computer is.
- **Source**: the computer where the files are. **Sink**: the one that gets them.
- **Transfer**: one drag that reached the edge, with everything in it. **Item**: what the user took, a file or a folder.
  **Entry**: an item, or anything inside a folder.
- **Files channel**: the SSH session of section 4. **File service**: the program on the Host.

## 3. Measured facts this design rests on

Measured on Omarchy 4.6 (Hyprland 0.57.2) and macOS 27.3 with the real Lan Mouse 0.11.0 and throwaway programs, 2026-12-23. The hand was
synthetic (events posted where hardware events enter); 9 of 9 repeats passed, both directions together.

- Lan Mouse crosses on `mouseMoved` only, never while macOS reports a dragged button. So a drag has to end on one computer and
  start again on the other. A `leftMouseUp` posted while the panel at the edge has the drag ends it there as a drop, which also
  gives access to the files. Then one `mouseMoved` at the edge that goes on outward crosses. Together about 40 ms.
- Hyprland lets a client start a drag with a surface that was never shown and serial 0; it checks neither serial nor button. When
  the hand lets go, Lan Mouse forwards the release, and that drops the files, although no button was pressed on the Host.
- From the Host: a `leftMouseUp` posted on the Mac while the hand is on the Host is forwarded by Lan Mouse. It ends the Host's drag and
  leaves no button held there. A release by another virtual pointer leaves Lan Mouse's button held.
- On the Mac a drag starts only from a press. A panel under the pointer and a posted `leftMouseDown` are enough. The drag then follows
  `mouseMoved` and `leftMouseDragged`.
- The position of the pointer does not tell on which computer it is. A movement that reaches a listener at the end of the annotated
  session events does: Lan Mouse lets nothing through while the hand is on the Host.
- Finder takes a file promise, also for a folder and for a file that arrives seconds later, and adds " 2" to a name that exists. Brave
  ignores promises and reads the address, so there the file must be complete.
- macOS gives another program only the addresses of files that exist when the drag begins. So a program that reads addresses refuses a
  file that is still arriving, as if it took no files at all.
- Folio gives up when the list of addresses takes more than 1 s. A FUSE file that has its final size, and whose reads wait for the
  bytes, works in Folio and in Chromium (40 MB at 10 MB/s, content compared).
- Folio moves a file on the same file system even when only a copy is offered. So the Host's programs never see an original.
- Lan Mouse's strip covers the last pixel of the Host's edge. A surface above it stops the pointer from crossing.
- The Host's own mouse never crosses. No carry starts with it.

### With a physical hand

Measured on 2026-12-24 with the user's own mouse, one file in each direction:

- The real button is still down after a posted `leftMouseUp`, and both directions carry to the drop.
- A listener at the start of the hardware events sees the hand while Lan Mouse holds it (section 6.1).
- The hand goes on after the posted `leftMouseUp`: 4 ms later the program that had the drag got a `leftMouseDragged` and began a second
  one. Nothing would end that one, because the real release goes to the Host. So the takeover must not let it begin.
- A panel that is put under a moving pointer can miss it. The press needs several tries that follow the pointer.

Measured with the installed app: 1 GB from `~/Documents` was read for 46 s after the drop, without a question from macOS.

## 4. Processes and the channel

```
Mac                                                      Host
Diarchy.app
  └─ Diarchy Windows.app                                 diarchy-files.service
       (edge, drags, reads and writes files)               diarchy-files daemon (C: edge, drags, FUSE, files)
         └─ diarchy-ssh --own -- diarchy-files channel ─►  diarchy-files channel ─ Unix socket ─┘
```

- **The helper does the Mac's part**, because it has the permission to post events and already knows how to cross. It is a child of
  Diarchy.app, so no new permission is asked for. It runs when window passing or the link is on (`DIARCHY_WINDOWS`,
  `DIARCHY_LINK`), and does only the parts that are on. Files belong to the link. Streaming suspends windows, not files.
- **The Host's part is a service** and not a child of the connection: a program that got a file's address may read it later, when the
  Mac is gone. It is one C program, because the toolkits cannot start a drag without a press.
- **The channel has a connection of its own**, as the receiver that it replaces had, so the number of connections stays the same and a
  large file never holds up the clipboard or a picture.
- A second channel ends the first one. No port is opened and nothing runs as root. The mount uses `fusermount3`, part of `fuse3`,
  which `xdg-desktop-portal` needs too. For that the unit must not set `NoNewPrivileges`.

## 5. The files channel

The header is that of the windows' media channel: `size` (u32, bytes of the payload), `type` (u8, an ASCII letter), `stream` (u32); big
endian. A payload is at most 1 MiB. Unknown types are ignored. Text is UTF-8 and fills the rest of its payload.

Stream 0 is the connection. Every transfer has a number that is used once in a connection: odd from the Mac, even from the Host.

| Type | Direction | Payload |
|---|---|---|
| `H` hello | both, first | u16 protocol = 1, version |
| `P` ping, `p` pong | both | u64 token |
| `K` settings | Mac to Host, after `H` and after a change | u8 the Host's edge: 0 left, 1 right, 2 top, 3 bottom; u8 carry: 1 a drag can be carried over |
| `B` hand | Mac to Host | u8: 1 the hand pressed the left button on the Host, 0 it let go |
| `O` offer | source to sink | u8 mode: 0 carry, 1 folder; then the items as entry records |
| `I` picture | Mac to Host, after `O` | u16 width, u16 height (pixels), u8 scale, BGRA premultiplied: what hangs on the pointer |
| `T` taken | Host to Mac | empty: the Host's drag ended and its edge is free |
| `E` entries | source to sink | entry records of what is inside the folders; a folder comes before what it holds |
| `Y` complete list | source to sink | u32 entries, u64 bytes, both of everything that is sent, the items too; u32 left out |
| `D` data | source to sink | u32 entry, u64 offset, then at most 64 KiB |
| `F` file end | source to sink | u32 entry, u8: 1 complete, 0 it could not be read or changed meanwhile |
| `A` arrived | sink to source | u64 bytes of data taken on this stream so far |
| `V` back | sink to source | empty: the drag came back over the edge (section 6.4) |
| `R` result | sink to source | u8: 0 dropped, 1 cancelled, 2 put into `Drop`, 3 failed; reason |
| `X` stop | both | reason. The transfer is over; nothing more is sent on it |

Entry record: u32 number (from 1), u32 number of the folder that holds it (0: an item), u8 kind (0 file, 1 folder), u8 flags (bit 0:
executable), u64 size, i64 modification time in nanoseconds, u16 length of the name, name.

Rules:

- **The list first.** `O` is sent at once with what a look at each item gives. Then `E` and `Y`. Data may flow
  before the list is complete: the Host does so, the Mac reads all folders first.
- Data of a file comes in order, and files one after the other.
- **Order.** `D` and `F` wait behind all other messages, and keep their order among themselves: an `F` that overtook its data would
  call half a file complete. So an entry is always listed before its data comes. An `X` throws away what of its transfer still waits.
- **Window.** A source has at most 2 MiB on the way that `A` did not confirm. So a message that matters to the hand never waits
  behind more than that. The sink confirms at least every 256 KiB, and once more when everything is there, also when that was 0 bytes:
  this last `A` is how the source knows that it is done.
- **End.** A source keeps a transfer, and knows its originals, until it has the last `A` and an `R` 0 or 2. A small file has arrived
  long before the hand lets go, and the drag can still come back (`V`). `V`, `R` 1, `R` 3 and `X` end it at once.
- Data flows from the start of the drag, not from the drop, so a small file is there before the user lets go.
- Each end sends a `P` every 3 s. An end that heard nothing for 12 s closes the channel. Every transfer that is not complete fails then;
  what is complete stays usable.
- `R` 0 and 2 say where the files went; data goes on until everything has arrived. `R` 1 and 3 and `X` stop it.

## 6. The drag

### 6.1 Who has the hand

The helper listens to the left button in two places: where hardware events enter, before Lan Mouse, and at the end of the annotated session
events, behind it. A press that comes to the first and within 15 ms not to the second was made on the Host: `B` 1. Its release is `B` 0.
Events that Diarchy posts carry a mark and do not count. Movements are listened to only while the pointer is expected back, so the
listeners cost nothing at rest.

### 6.2 Mac to Host

1. While a file is dragged on the Mac (the drag pasteboard changed since the press and has file addresses), a panel lies on the edge: the
   whole side of the outermost screen, 8 points wide. A soft band in the accent colour shows that the edge takes files.
2. The drag enters the panel. Carry is possible when KVM is on, the channel is up and the helper may control the Mac. Then: post
   `leftMouseUp`, take the files from the drop, send `B` 1, `O` with mode 0 and the picture, and cross. From then on the hand holds the
   button on the Host, and its release is `B` 0. Otherwise the panel waits for the real release and sends `O` with mode 1.
3. The Host starts its drag: `text/uri-list` with addresses in the mount (section 7.2), copy only, and the picture.
4. The hand lets go. The program under the pointer takes the files: `R` 0. Nothing there takes files: `R` 1, and nothing is kept.
5. `B` 0 came before the drag began, or within 1 s after it and nothing took the files: the user let go at the edge. They go to
   `~/Drop/from-mac`: `R` 2.
6. The drag is still alive 400 ms after `B` 0: it is ended as cancelled, so that nothing sticks to the pointer.
7. The pointer still moves on the Mac 500 ms after the crossing: Lan Mouse did not take it. The Mac sends `X`, and the files again
   with mode 1.

### 6.3 Host to Mac

1. While the hand holds the button on the Host (`B`), an invisible surface, 2 pixels wide, lies on the whole edge above Lan Mouse's strip.
   Only a drag of files reaches it; a selection or a window that is being moved keeps the pointer. With KVM off there is no strip and no
   `B`: then the middle 240 pixels of the edge take files all the time, for the Host's own mouse, with mode 1.
2. A drag with `text/uri-list` enters it. The service reads the list while the drag hangs there and sends `O` with mode 0.
3. The Mac posts `leftMouseUp`, which ends the Host's drag on the surface. The service takes the surface away and sends `T`.
4. The Mac pushes the pointer over with `mouseMoved` outward until it is back (section 3), 1 s at most. Without it: mode 1.
5. A panel under the pointer, a posted `leftMouseDown`, and the drag goes on with the real files' names and icons. Each item is a file
   promise that has the address of the arriving copy too.
6. The hand lets go.
   - Finder asks for the promise: it gets a copy of the item as soon as that is complete.
   - Another program took the address, and the item was complete: done.
   - Nobody took it, and an item was not complete when the drag began: a program that reads addresses could not take it (section 3). So
     everything goes to `~/Drop/from-host` when it is complete, `R` 2, and a notice says so.
   - Nobody took it and the drag had begun less than 1 s before: the user let go at the edge. They go to `~/Drop/from-host`, `R` 2.
     Until the pointer has been 24 pixels away from the edge, the panel of step 5 stays under it and takes nothing: a window that
     happens to lie at the edge, such as a terminal, would take the files without a sign.
   - Nobody took it later than that and all was complete, or Escape ended the drag: `R` 1, and nothing is kept.
7. The real button came up before the drag began: mode 1.

### 6.4 Back again

Someone who pushes a file against the edge by accident must be able to take it back. A drag that Diarchy started carries a private type
with the number of its transfer. When it reaches the edge of the sink, the sink ends it, sends `V` and crosses back as above. The source
starts a drag with the original files, as if they had never left, and the copy is thrown away.

Such a drag begins on the edge itself. So an edge takes a drag of Diarchy's own only after that drag has been away from it.

## 7. On the Host

### 7.1 `diarchy-files`

C, in `host/files/`, built on the Host by its installer with `wayland`, `fuse3` and a compiler.

- `diarchy-files daemon`: the service. One thread for Wayland, the socket and the state; FUSE's own threads; one thread per transfer that
  reads the Host's files.
- `diarchy-files channel`: joins stdin and stdout to the service's socket, `$XDG_RUNTIME_DIR/diarchy/files.sock` (mode 0600).
- It lives with the graphical session. When Hyprland goes, it ends, and systemd starts it with the next one.
- The edge lies on the outermost real output of that side; outputs named `DIARCHY-W…` do not count.
- A locked session starts no drag: the transfer ends with `R` 3 and "Unlock the host first".

### 7.2 Files that are still arriving

- The mount is `~/.cache/diarchy/files`, read-only, `nosuid`, `nodev`. Its top has one folder per transfer, and there the items by name.
  Bytes are stored next to it, in `~/.cache/diarchy/files.data`.
- Items exist from the first moment with their final size. A read waits until its bytes are there. Listing a folder, and looking for a name
  in it, waits for `Y`. When a transfer fails, waiting calls end with `EIO` at once.
- Files have the mode 0644 or 0755 and their modification time, so a copy of them is an ordinary file. Writing and deleting answer `EROFS`.
- A transfer stays for 24 hours after its drop, because a browser or an editor may read the address late. A cancelled one goes at once.
  Everything goes when the service starts.
- `Drop`: when complete, the items are moved there. Until then they have a hidden name in the same folder.

### 7.3 Sending

- Paths come from the drag's list: `file://` addresses without a host or with this one. Folders are read without following links.
- Links, sockets, devices and names that are not UTF-8 are left out and counted in `Y`. A drag of only such things is refused.
- A file that changes size or time while it is read ends with `F` 0.

## 8. On the Mac

- `DiarchyWindowsCore/Files` holds what needs no screen: messages, the reading and writing of files, the state of each transfer and the
  decisions of section 6. `DiarchyWindows/Files` holds the panel, the listeners, the drag and the channel.
- Arriving files are written to `~/Library/Caches/dev.sebastiangmz.diarchy/files/<transfer>/` under a hidden name and get their own name
  when they are complete, a folder when all of it is. So an address never leads to half a file. They stay for 24 hours after the drop.
- Files that the user drags are read by the helper itself, for as long as it holds what the drop gave it, so no second copy is made.
- Two names in one folder that this Mac's disk takes for the same (`a.txt`, `A.txt`): the second one arrives as `A 2.txt`.
- **Menu.** While files are on the way: what, how much of it, and Stop. The link's row says when files cannot cross and why.
- **Notices** come from the computer that got the files, where the user looks: files are in `Drop`, something was left out, a transfer
  failed. When the Host fails or refuses a transfer (`R` 3), the Mac says so too, because a locked Host shows no notice. A transfer
  that just works says nothing.

## 9. Failures

| Situation | What happens |
|---|---|
| The connection drops during a transfer | It fails on both ends with a notice; programs that wait get a read error. The channel connects again |
| Not enough space (512 MB must stay free) | Refused as soon as the size is known |
| A name with `/`, `.` or `..`, or empty | The transfer is refused: such a name can only come from a broken or hostile peer |
| More than 100 000 entries, or 1000 items | Refused, with a notice |
| Accessibility is not granted | Files left at the edge still go to `Drop`; the menu says what is missing |
| The Host has an older Diarchy | "Update Diarchy on the host", as for windows |
| FUSE is missing or the mount fails | The Host's part is `unavailable` with the reason in the probe; nothing appears at the edges |
| KVM is switched off during a carry | The Host's drag is cancelled |

## 10. Security

- The Mac takes an `O` with mode 0 only while its hand holds the button on the Host. With mode 1 files can only land in
  `~/Drop/from-host`. So a Host that somebody else controls can put files there, as today, and nowhere else.
- Names are checked on arrival by the sink. Everything is created new, below a folder opened by the sink, and links are never followed.
- Only the user can read the mount, the store and the socket. Names and paths are never logged.

## 11. What goes away

`client/Diarchy File Portal.swift`, `client/File Portal Staging.swift`, `client/diarchy-file-portal-{send,receiver}`,
`host/diarchy-file-portal{,-remote,-ingest}`, `diarchy-file-portal.service`, their tests and artifact cases. Both installers remove what
an older version left. `diarchy-link` keeps the clipboard only. `diarchy-file`, Diarchy Drop and the `Drop` folders stay.

## 12. Tests

- Swift tests for everything in `DiarchyWindowsCore/Files`; Python tests for installers, probe, `diarchy-link` and doctors, in CI.
- `tests/lab/test_files.py` runs the service in the isolated Hyprland of `tests/lab/lab`, with a real mount, a real drag into a GTK window
  and a fake Mac on the socket.
- Live, both directions: one file, several, a folder with accents in its names, 1 GB, into Finder, Brave, Folio, Chromium and a terminal;
  letting go at the edge; back again; the connection cut in the middle; compared by checksum.
