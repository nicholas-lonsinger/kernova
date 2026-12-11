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

A call on a file a copy names can make macOS ask the user for access on
Kernova's behalf: on macOS 27.3 (2026-12-10), a copy in Photos raised
"Allow “Kernova” to access your photo library?" from `open()` inside
`URL.bookmarkData`, sampled while `sandboxd` sent `TCCAccessRequest
service=kTCCServicePhotos` for Kernova. The far side's ask for a copied
file can come from any program there, a clipboard manager reading every
new clipboard as much as a paste, and nothing tells Kernova which asked,
so a prompt at that ask can come with no act by the user toward the VM.
