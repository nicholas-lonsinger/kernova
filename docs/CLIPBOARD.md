# CLIPBOARD.md

Read this before designing or extending host↔guest clipboard code.

## No Kernova-imposed size bound

A copy/paste that works between two apps on one Mac works host↔guest, at
any size. Given a fixed ceiling and a mechanism that removes the need for
one — a spill to disk served back memory-mapped, a container streamed
rather than staged — build the mechanism. The one ceiling,
`ClipboardPasteLimit`, stands on a platform deadline: a promised flavor's
bytes are pulled inside the consumer's synchronous provider callback, a
wait the consumer abandons.

## Pay on consume

Bytes cross the boundary only when a consumer of the receiving clipboard
asks for them, whether a copy or a clipboard command offered them: a
paste, or another app reading the clipboard. On a GNOME desktop the
desktop itself is one: its clipboard manager reads the text or image of
every new clipboard owner at once, so a Mac copy's text or image crosses
into a Linux guest as soon as it is offered
([research note](research/2026-12-06-linux-background-clipboard.md)).
The source's own disk is paid the
same way: a file iCloud Drive or another File Provider evicted is
downloaded by the pull that reads it (`DatalessMaterialization`). Given an optimization
that reads, hashes, archives or sends a payload earlier for some subset —
a small payload inlined in the offer, a file pre-staged so the paste is
instant — reject it: a path that pays early for one case is a second data
path.

## A copy reaches no file

A copy, on the Mac or in a macOS guest, is read from what the pasteboard
declares — its change count, its items and their types — and nothing
else. Reading an item's `public.file-url` takes a sandbox grant of the
file it names
([research note](research/2026-11-18-pasteboard-file-grants.md)), and a
call on that file may make macOS ask the user for access on Kernova's
behalf: on macOS 27.3 (2026-12-10) `open()` inside `URL.bookmarkData`, at
a copy in Photos, raised the photo-library prompt. A file a copy names is
reached only when the far side asks for it, every call on it off the main
thread. That ask may come from any program there, a clipboard manager
reading every new clipboard as much as a paste, and Kernova cannot tell
them apart, so a prompt can still come with no act by the user toward the
VM. A copy calls in no file promise: AppKit takes one only during a drag
([research note](research/2026-12-09-pasteboard-copy-stages.md)). A drop,
which the user aims at the VM, reads its files at once.
