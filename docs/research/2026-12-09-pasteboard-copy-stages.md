# The stages a copy reaches the pasteboard in, as a reader in another process sees them

**Date:** 2026-12-09 · **Host:** macOS 27.3 (26C60), command-line probes

## Question

`/usr/bin/pbcopy` copies with `declareTypes(_:owner:)` and then `setString(_:forType:)`. Between a copy taking the
pasteboard and its bytes arriving, what does another process reading the pasteboard see: its change count, its
items and types, and the bytes a read of a declared type returns? Does anything a reader sees without asking for the
bytes change when they arrive?

## Method

`otool -arch arm64e -tV /usr/bin/pbcopy` shows it calling `declareTypes:owner:` with a nil owner (`mov x3, #0x0`),
then `setString:forType:` on the same pasteboard.

Every probe below is one build of the source at the end of this note, run on private named pasteboards, writer and
reader as separate processes, each scenario a fresh pasteboard. The writer repeats pbcopy's two calls, with a sleep
between them or none; the reader runs in a tight loop.

1. pbcopy's calls with a 2 s gap, 3 bytes: a `watch` and an `ask` reader.
2. pbcopy's calls with no gap, at 3 bytes, 16,777,184 bytes and 267,386,880 bytes: an `ask` reader.
3. 200 writes of 8 bytes from one writer process, 20 ms apart: an `ask` reader.
4. A writer that declares and exits without writing: a `watch` reader.
5. `clearContents()`, a 1 s gap, then `setString`: a `watch` reader.
6. The cost of reading what a pasteboard declares, as `changeCount` plus each item's `types`, or as `changeCount` plus
   the item count plus `NSPasteboard.types`, over 20 readings of a pasteboard holding 1 or 1,000 items.

## Observed

1. `declareTypes` moved the change count from 0 to 1; `setString` left it at 1, in every scenario.
2. For 1.5–4 ms after the count moved, the pasteboard held no item and declared no type. Then one item declaring
   `public.utf8-plain-text` appeared, with `NSPasteboard.types` `["public.utf8-plain-text", "NSStringPboardType"]`,
   whether or not `setString` had run (1, 2). From one writer process repeating the write, 129 of 200 counts showed
   no item first, for 0.07–1.57 ms, median 0.20 ms (3).
3. A read of the declared type's bytes made after the item appeared and before `setString` ended blocked until it
   ended and returned nil, the count unchanged: after 2,008 ms with the 2 s gap (1), 3.3 ms at 16,777,184 bytes and
   60.4 ms at 267,386,880 bytes with none (2). A read made at once after it returned the bytes: 3 bytes in 0.4 ms,
   16,777,184 in 4.3 ms, 267,386,880 in 53.7 ms. At 3 bytes with no gap, `setString` had ended before the item
   appeared, and the first read returned the bytes (2); so did each of the 200 in (3).
4. Through `setString`, nothing the `watch` reader samples changed: the count, the item count, `NSPasteboard.types`,
   each item's `types`, `availableType(from:)` and `canReadItem(withDataConformingToTypes:)` (1).
5. A writer that declared and exited without writing left the count at 1 and no item (4).
6. After `clearContents()` the pasteboard held no item for the whole 1 s gap; the item appeared with its type when
   `setString` ran, the count still 1 (5).
7. A reading of the count and each item's types took 0.33 ms at 1 item and 2.75 ms at 1,000; a reading of the count,
   the item count and `NSPasteboard.types` took 0.010 ms and 0.033 ms (6).

Not measured: the general pasteboard, where other processes read every copy too; a copy written through
`writeObjects(_:)` or an owner that provides its data on request; another macOS release.

## Consequence

A copy reaches the pasteboard in three states a reader can meet: taken, with no item (2, 5, 6); declared, its types
listed and its bytes not yet there (2, 3); and written. The change count moves only on entering the first (1),
matching Apple's `changeCount`, which "increments each time the pasteboard ownership changes". The item count and the
declared types tell the first state from the second, and are as cheap to read as the count (7). Nothing a reader sees
without asking for the bytes tells the second from the third (4): a read of a declared type that returns nil, the
count unchanged, may be a read made while its copy is still writing it, and a read after it gets the bytes (3).

## Source

```swift
// Probes how a copy reaches a pasteboard, and what a reader in another process sees meanwhile.
// Build: swiftc -O pasteboard-stages.swift -o pasteboard-stages
// Every command takes a pasteboard name; use a private one (the general pasteboard is "Apple CFPasteboard general").
//
//   write <name> <bytes> <gap-ms> [declare|clear] [rounds] [round-gap-ms]
//       declare: declareTypes([.string], owner: nil), sleep <gap-ms>, setString — /usr/bin/pbcopy's calls
//       clear:   clearContents(), sleep <gap-ms>, setString
//   declare-only <name>          declareTypes([.string], owner: nil), then exit without writing
//   watch <name> <seconds>       print every change of what a reader sees without asking for bytes
//   ask <name> <seconds>         at each new change count, once item 0 declares .string, ask for its bytes at once;
//                                after a nil, ask again; then report how long each count showed no item
//   items <name> <n> <seconds>   write <n> items of two types each and stay alive
//   cost <name> <rounds>         time two readings of what a pasteboard declares
import AppKit
import Foundation

let args = CommandLine.arguments
let pasteboard = NSPasteboard(name: NSPasteboard.Name(args[2]))
let start = Date()
func ms() -> Double { Date().timeIntervalSince(start) * 1000 }
func fmt(_ value: Double) -> String { String(format: "%.2f", value) }
func say(_ line: String) {
    print(String(format: "%10.3f ms  ", ms()) + line)
    fflush(stdout)
}

switch args[1] {
case "write":
    let bytes = Int(args[3])!
    let gap = Double(args[4])!
    let clear = args.count > 5 && args[5] == "clear"
    let rounds = args.count > 6 ? Int(args[6])! : 1
    let roundGap = args.count > 7 ? Double(args[7])! : 0
    for round in 0..<rounds {
        let text = String(repeating: round % 2 == 0 ? "a" : "b", count: bytes)
        let before = pasteboard.changeCount
        let taken = clear ? pasteboard.clearContents() : pasteboard.declareTypes([.string], owner: nil)
        let tookAt = ms()
        if gap > 0 { usleep(useconds_t(gap * 1000)) }
        let setAt = ms()
        let ok = pasteboard.setString(text, forType: .string)
        if rounds == 1 {
            say(
                "\(clear ? "clearContents" : "declareTypes") \(before) -> \(taken) at \(fmt(tookAt)) ms; "
                    + "setString(\(bytes) B) \(fmt(setAt))..\(fmt(ms())) ms ok=\(ok); count now \(pasteboard.changeCount)")
        }
        if roundGap > 0 { usleep(useconds_t(roundGap * 1000)) }
    }
    if rounds > 1 { say("\(rounds) writes done; count now \(pasteboard.changeCount)") }
case "declare-only":
    say("declareTypes -> \(pasteboard.declareTypes([.string], owner: nil)); exiting without setString")
case "watch":
    let seconds = Double(args[3])!
    var last = ""
    while ms() < seconds * 1000 {
        let count = pasteboard.changeCount
        let items = pasteboard.pasteboardItems ?? []
        let line =
            "count=\(count) items=\(items.count) types=\((pasteboard.types ?? []).map(\.rawValue)) "
            + "itemTypes=\(items.map { $0.types.map(\.rawValue) }) "
            + "availableType=\(pasteboard.availableType(from: [.string])?.rawValue ?? "nil") "
            + "canReadItem=\(pasteboard.canReadItem(withDataConformingToTypes: [NSPasteboard.PasteboardType.string.rawValue]))"
        if line != last {
            say(line)
            last = line
        }
    }
case "ask":
    let seconds = Double(args[3])!
    var seen = pasteboard.changeCount
    var asked = seen
    var emptySince: Double?
    var empty: [Double] = []
    var asks = 0
    var nils = 0
    while ms() < seconds * 1000 {
        let count = pasteboard.changeCount
        let items = pasteboard.pasteboardItems ?? []
        if count != seen {
            seen = count
            emptySince = items.isEmpty ? ms() : nil
        }
        if !items.isEmpty, let since = emptySince {
            empty.append(ms() - since)
            emptySince = nil
        }
        guard count != asked, items.first?.types.contains(.string) == true else { continue }
        asked = count
        asks += 1
        let askedAt = ms()
        let first = items[0].data(forType: .string)
        let took = ms() - askedAt
        guard first == nil else { continue }
        nils += 1
        let againAt = ms()
        let again = (pasteboard.pasteboardItems ?? []).first?.data(forType: .string)
        say(
            "count \(count): first ask NIL after \(fmt(took)) ms, count then \(pasteboard.changeCount); "
                + "second ask \(again.map { "\($0.count) B" } ?? "NIL") after \(fmt(ms() - againAt)) ms")
    }
    say("asks \(asks), first asks nil \(nils)")
    if !empty.isEmpty {
        let sorted = empty.sorted()
        say(
            "counts that showed no item first: \(sorted.count); for min \(fmt(sorted[0])) "
                + "median \(fmt(sorted[sorted.count / 2])) max \(fmt(sorted[sorted.count - 1])) ms")
    }
case "items":
    let n = Int(args[3])!
    pasteboard.clearContents()
    let items = (0..<n).map { index -> NSPasteboardItem in
        let item = NSPasteboardItem()
        item.setString("item \(index)", forType: .string)
        item.setString("https://example.invalid/\(index)", forType: .URL)
        return item
    }
    say("wrote \(n) items: \(pasteboard.writeObjects(items))")
    usleep(useconds_t(Double(args[4])! * 1_000_000))
case "cost":
    let rounds = Int(args[3])!
    func time(_ label: String, _ body: () -> Int) {
        var total = 0.0
        for _ in 0..<rounds {
            let t0 = Date()
            _ = body()
            total += Date().timeIntervalSince(t0)
        }
        say("\(label): \(String(format: "%.3f", total / Double(rounds) * 1000)) ms per reading")
    }
    time("change count + each item's types") {
        pasteboard.changeCount + (pasteboard.pasteboardItems ?? []).map { $0.types.count }.reduce(0, +)
    }
    time("change count + item count + the pasteboard's types") {
        pasteboard.changeCount + (pasteboard.pasteboardItems?.count ?? 0) + (pasteboard.types?.count ?? 0)
    }
default:
    print("unknown command \(args[1])")
}
```
