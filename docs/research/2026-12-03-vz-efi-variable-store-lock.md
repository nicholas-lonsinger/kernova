# A VM's process keeps the EFI variable store's lock after it closes the disk

**Date:** 2026-12-03 · **Host:** M1 Max (MacBookPro18,4), 32 GB, macOS 27.2.1
(26B131), Xcode 27 SDK · **Binary:** Debug build of `3ea60e32`, sandboxed,
driven through its own `Contents/Helpers/kernova` · **Guest:** a
`--new-machine` clone of Ubuntu Desktop 26.04.1, EFI boot, 4 vCPUs, 8 GB

## Finding

Virtualization's per-VM process (`com.apple.Virtualization.VirtualMachine`)
holds an exclusive advisory lock on `EFIVariableStore` while the VM runs, and
keeps it after Kernova releases the `VZVirtualMachine`: the process closes
`Disk.asif` and frees that lock at once, and frees the store's lock 60–150 ms
later, about when it exits.

A start or restore of the same VM whose new process reaches the store while
the old process still holds it is refused:

```
Invalid virtual machine configuration. The boot loader is invalid.
VZErrorDomain 2 → VZErrorDomain 2 → VZErrorDomain 50002
```

`VZError.h` in the macOS 27 SDK declares 50002 as
`VZErrorEFIVariableInaccessible`, "the framework can't access the EFI variable
store", `API_AVAILABLE(macos(27.0))`. The chain carries no POSIX error, where
the auxiliary storage's lock refusal carries `EAGAIN`
([2026-09-23-two-instances-same-vm.md](2026-09-23-two-instances-same-vm.md)).

## The window after a suspend

30 cycles of `kernova suspend` followed at once by `kernova resume`, all of
which resumed. Times are after `kernova suspend` exited:

| Event | Earliest | Latest |
|---|---|---|
| `Disk.asif` lock free | before the exit | before the exit |
| `kernova resume` began | 26 ms | 41 ms |
| `EFIVariableStore` lock free (old process) | 63 ms | 148 ms |
| `EFIVariableStore` lock held (new process) | 181 ms | 214 ms |

The smallest gap between the old process letting go and the new one taking
the lock was 44 ms. In the unified log the old process's XPC connection is
invalidated in the same millisecond as Kernova's "Saved state" record, its
ASIF defrag — the disk closing — follows within a millisecond, and
`launchservicesd` records it quitting about 200 ms later.

## The failure on record

The host's log for 2026-11-30 19:46 (issue #1823's second sighting, build
`cbac4177`, host macOS 27.2) shows the same VM's previous process closing its
disk at 19:46:46.650, Kernova building the restore's configuration at
19:46:47.283, the restore failing at 19:46:47.427, and `runningboardd`
invalidating the previous process's assertion at 19:46:47.843. That process
took 1.19 s to exit after closing its disk; the one before it in the same
run took 14 ms. The failed restore fell inside the 1.19 s.

## What else the store's refusal looks like

On a suspended clone, each followed by `kernova resume`:

| Store | Result |
|---|---|
| A third process holds a shared `flock` | Refused: `VZErrorDomain 2 → VZErrorDomain 2 → VZErrorDomain 50002`. Resumed on the next attempt once the lock was released. |
| Mode `000` | Refused, same wording: `VZErrorDomain 2 → VZErrorDomain 2 → NSPOSIXErrorDomain 13` |
| Same size, random bytes | Resumed |

## Method

1. Lock state from a probe run as a third process: one descriptor per file,
   a non-blocking shared `flock(2)` tried and released every millisecond, each
   change logged with its time.
2. `kernova suspend` and `kernova resume` in a loop with no delay between
   them, each command's start and exit timed; 6 s of running between cycles.
3. Process lifetimes and disk activity from
   `/usr/bin/log show --predicate 'process CONTAINS "Virtualization.VirtualMachine" …'`,
   `launchservicesd`'s `CHECKIN`/`QUITTING` records and `runningboardd`'s
   assertion records.
4. The held lock: `python3 -c 'fcntl.flock(fd, LOCK_SH); sleep(6)'` on the
   store, started half a second before `kernova resume`.
