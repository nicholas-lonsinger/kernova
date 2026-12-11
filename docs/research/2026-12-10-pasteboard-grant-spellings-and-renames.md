# Which spellings of a file a pasteboard grant's give-back matches, and what a grant covers after a rename

**Date:** 2026-12-10 · **Host:** macOS 27.3 (26C60), command-line probes

## Question

When a sandboxed process gives back a grant a pasteboard read took, does the give-back match only the spelling of
the path the grant was taken through, or every spelling of the same file? Does an item's `public.file-url` read the
same every time within a generation? And when a copied file is renamed before its URL is first read, which path does
the read's grant cover?

## Method

An unsandboxed writer and a reader ad-hoc signed with `com.apple.security.app-sandbox` alone, its bundle identifier
embedded in the Mach-O, the 2026-11-18 note's method. The binaries sat in a directory apart from the test files, a
fresh file per scenario, each scenario a fresh reader process on a private named pasteboard (`NSPasteboard(name:)`).
The writer put up one item whose `public.file-url` was a given string, set as data on an `NSPasteboardItem`, and
stayed running until the scenario ended. The reader took one step per line:

- read item 0's `string(forType: .fileURL)` through a fresh `pasteboardItems`, or through the items fetched before;
- `open(2)` a path read-only, which fails `EPERM` without a grant;
- `stopAccessingSecurityScopedResource()` on `URL(string:)` of a given string.

Spellings of one file under `/private/tmp`: the canonical path; `/tmp/…`; `/System/Volumes/Data/private/tmp/…`; a
symbolic link in another folder naming it; and its file reference URL (`file:///.file/id=…`, made with
`CFURLCreateFileReferenceURL`, since Swift's `URL` bridging turns a reference URL back into a path URL). Between
steps, from outside the sandbox, the writer wrote a new generation or a file was renamed. Each spelling scenario ran
twice; Foundation's `resolvingSymlinksInPath()` and `standardizedFileURL` were read of each spelling unsandboxed.

## Observed

1. With nothing read, every spelling failed `open` with `EPERM`.
2. A read through `/tmp/…`, `/private/tmp/…` or the Data volume's spelling took a grant: the file opened through
   every spelling.
3. One give-back through another spelling, which had taken nothing, then closed the file through every spelling:
   `/private/tmp/…` for a grant taken through `/tmp/…` and the reverse, `/private/tmp/…` for one taken through the
   Data volume's spelling and the reverse, and the symbolic link for one taken through the file's own path.
4. A read through the symbolic link's path left the file closed through every spelling, the link's included.
5. `resolvingSymlinksInPath()` gave one path, `/tmp/…`, for every spelling, the reference URL's included;
   `standardizedFileURL` left the link's spelling and the Data volume's apart from it. A reference URL's `path`
   names where the file is now.
6. Every read of an item's `public.file-url` in a generation, through the items fetched before or a fresh fetch,
   returned the same string as the first, before and after the file was renamed: a path URL as written, and a
   reference URL as `file:///.file/id=…`.
7. An item holding a file reference URL, its file renamed after the write and before the first read, took a grant
   of the path the file had when written: the file did not open at its new path, and once renamed back it opened.
   So did a rename made a second after the write.
8. Method: with the writer exiting within milliseconds of its write, 7 of 8 first reads took no grant; with the
   writer running, or a second after it exited normally or was killed, every read took one.

## Consequence

A give-back matches a grant of the file it names however the path is spelled (3), so a count of who holds a file
keys each grant by the path with its links resolved (5); a key by the path as given lets a pasteboard read that took
no grant give back a grant another holder took through another spelling. That resolution reaches the file system,
and so does a reference URL's path (5).

The grant a copy's read takes covers the path its file had at the copy (7), so a copied file renamed or moved before
its URL is first read is not reached through that grant, while the item still names it (6).
