# Pasteboard reads that take no sandbox grant, read-backs of a process's own files, and a dead owner's promises

**Date:** 2026-11-30 · **Host:** macOS 27.2.1 (26B131), command-line probes

## Question

When a sandboxed process reads a pasteboard item that names a file, does reading the item's types, or a type other
than its `public.file-url`, take a grant of the file? Does reading back a `public.file-url` that names a file in the
process's own container take one, whichever process wrote it? And what does an item read once the process that
promised some of its types has died?

## Method

An unsandboxed writer, and a reader ad-hoc signed with `com.apple.security.app-sandbox` alone, its bundle identifier
embedded in the Mach-O. The binaries sat in a directory apart from the test files (12). Private named pasteboards
only; every scenario a fresh reader process.

The meter: `string(forType: .fileURL)` on a fresh `pasteboardItems` of foreign files, then `open(2)` of each until the
first fails.

- Reads that are not the file URL: the writer put 1,000 items on a pasteboard, each a foreign file's `public.file-url`
  and a custom type holding a few bytes. The reader read some of each item's types, then opened the files by their
  computed paths.
- Own-container paths: 1,000 files in the reader's container `Data/tmp`, at 213-character paths, put on a pasteboard by
  the reader itself — as data, or as promises an `NSPasteboardItemDataProvider` served — or as data by another
  instance of the same bundle identifier that then exited. The reader read them back with `pasteboardItems` and
  `data(forType: .fileURL)`, in some scenarios calling `stopAccessingSecurityScopedResource()` on each path after.
- A dead owner's promises: the unsandboxed writer put up one item of one type as data and two types promised from one
  provider, one of them `public.file-url`. A reader read one promised type; the writer was killed with SIGKILL, its pid
  confirmed gone, and after 0.5 s the item was read again. Eight scenarios: the reader sandboxed or not, either
  promised type the provided one, and two read orders.

## Observed

1. A fresh meter read 1,458 files of 213-character paths before the first `open` failed `EPERM`, in each of 8 runs.
   At the failing item the process logged `sandbox_extension_consume failed: 12 (Cannot allocate memory)`. Reading 400
   foreign file URLs first left the meter at 1,058.
2. With nothing read, all 1,000 foreign files failed `open` with `EPERM`. Reading every item's `types` and its custom
   type's `data(forType:)`, once or twice, left all 1,000 failing `EPERM` and the meter at 1,458.
3. Every item listed `public.file-url` among its `types`, and every custom-type read returned its data: 66 ms for the
   first pass over 1,000 items, 8 ms for the second.
4. Reading every item's `string(forType: .fileURL)` after that opened all 1,000 files and left the meter at 458.
5. Own-container files the reader had put up as data opened when read back, with the meter at 1,458, and so they did
   after one or two give-backs of each path. Put up as promises, the provider called 1,000 times, they opened when read
   back, with the meter at 1,458, with or without a give-back each.
6. Each read-back by the process that had written the items logged exactly 1,000
   `sandbox_extension_consume failed: 1 (Operation not permitted)` lines; scenarios that only wrote logged none.
7. Own-container files put up as data by another instance of the same bundle identifier, since exited, opened when
   read back with the meter at 458; with one give-back per path they opened and the meter read 1,458.
8. Reading back 1,000 items took about 27 ms written as data by the same process, 885 ms written as promises by the
   same process, and 305 ms written by the other instance.
9. In every dead-owner scenario, the pasteboard's `changeCount` did not move — 1 before the kill, after it, after all
   reads and 3 s later — and it held one item. A fresh `pasteboardItems` still listed all three types, the
   never-provided one included, in 0.01–0.03 ms.
10. The data type and the provided promised type read their values by `data(forType:)` and `string(forType:)` in under
    2 ms, whichever promised type was the provided one. The never-provided promised type read nil by both, in
    0.13–1.4 ms, on the first attempt and on repeats, without blocking.
11. Items fetched before the kill read the same, as did a reader process started after it; that later reader,
    sandboxed and given a provided `public.file-url`, opened the foreign file.
12. In a first run, with the reader's binary in the same directory as the foreign files, every foreign `open`
    succeeded with nothing read, and the meter never stopped. That run was discarded and the binaries moved to a
    directory apart.

Not measured: read-backs across instances of promised URLs, or with the writer still alive; a dead owner's promises
with a sandboxed writer, with more than one item, or with the writer killed while providing.

## Consequence

Of the reads of a file item measured, only its `public.file-url` took a grant of the file (2, 4): its `types` and a
custom type it holds as data cost the process's budget nothing, so a decision made from them spends none. The budget
is the 2026-11-18 note's within two files (1).

A read-back of a path in the process's own container needs no grant to open it and takes none from the budget when
this process wrote the item (5); the failed consume it logs (6) costs nothing. Written by an exited instance of the
same app, the same read takes a grant as a foreign file's does (7).

When an unsandboxed writer of one item was killed while not providing, the pasteboard stayed at the same generation
(9). What it had provided stayed readable (10, 11); what it never provided read nil at once on every attempt while the
item still listed the type (9, 10), so no later read gave that item what it had promised. A sandboxed writer, an item
among several, and a writer killed while providing were not measured.
