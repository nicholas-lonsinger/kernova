# A VM's process keeps its platform file locked until it exits

**Date:** 2026-12-03 · **Host:** M1 Max (MacBookPro18,4), 32 GB, macOS 27.2.1
(26B131), Xcode 27 SDK · **Binary:** Debug builds of `3ea60e32` and
`46b77697`, and for the unlock event `75276c6e` with its wait moved onto
`NOTE_FUNLOCK`, sandboxed, each driven through its own
`Contents/Helpers/kernova` ·
**Guests:** a `--new-machine` clone of Ubuntu Desktop 26.04.1 (EFI boot) and
the macOS 26.7.3 Ephemeral Mode VM, 4 vCPUs and 8 GB each

## Finding

Virtualization's per-VM process (`com.apple.Virtualization.VirtualMachine`)
holds an exclusive advisory lock on the VM's platform file — `EFIVariableStore`
for an EFI guest, `AuxiliaryStorage` for a macOS guest — while the VM runs, and
keeps it after Kernova releases the `VZVirtualMachine`. The process closes
`Disk.asif` and frees that lock at once, and frees the platform file's lock
60–180 ms later, about when it exits.

A start or restore of the same VM whose new process reaches the platform file
while the old process still holds it is refused as an invalid configuration:

| Guest | Refusal |
|---|---|
| EFI | `The boot loader is invalid.` — `VZErrorDomain 2 → VZErrorDomain 2 → VZErrorDomain 50002` |
| macOS | `Failed to lock auxiliary storage.` — `VZErrorDomain 2 → NSPOSIXErrorDomain 35` ([2026-09-23-two-instances-same-vm.md](2026-09-23-two-instances-same-vm.md)) |

`VZError.h` in the macOS 27 SDK declares 50002 as
`VZErrorEFIVariableInaccessible`, "the framework can't access the EFI variable
store", `API_AVAILABLE(macos(27.0))`.

## The window after a suspend

`kernova suspend` followed at once by `kernova resume`, 30 cycles on the EFI
guest and 12 on the macOS guest, all of which resumed. Times are after
`kernova suspend` exited:

| Event | EFI guest | macOS guest |
|---|---|---|
| `Disk.asif` lock free | before the exit | before the exit |
| `kernova resume` began | 26–41 ms | 27–62 ms |
| Platform file's lock free (old process) | 63–148 ms | 80–182 ms |
| Platform file's lock held (new process) | 181–214 ms | 201–310 ms |
| Smallest gap between the two | 44 ms | 37 ms |

In the unified log the old process's XPC connection is invalidated in the same
millisecond as Kernova's "Saved state" record, its ASIF defrag — the disk
closing — follows within a millisecond, and `launchservicesd` records it
quitting about 200 ms later.

## The failure on record

The host's log for 2026-11-30 19:46 (issue #1823's second sighting, build
`cbac4177`, host macOS 27.2, the EFI guest) shows the VM's previous process
closing its disk at 19:46:46.650, Kernova building the restore's configuration
at 19:46:47.283, the restore failing at 19:46:47.427, and `runningboardd`
invalidating the previous process's assertion at 19:46:47.843. That process
took 1.19 s to exit after closing its disk; the one before it in the same run
took 14 ms. The failed restore fell inside the 1.19 s.

## Who takes the lock, and what sees it

- Creating a `VZDiskImageStorageDeviceAttachment`, read-write or read-only,
  succeeds while another process holds an exclusive `flock` on the image, raw
  or ASIF, and while a raw image is attached on the host with `hdiutil`. The
  lock is the VM process's, taken at the start or restore.
- `fcntl(F_GETLK)` asked about a write lock reports any `flock` another
  process holds on the file, shared or exclusive, with `l_pid` -1; asked about
  a read lock it reports only an exclusive one.
- A raw image attached on the host with `hdiutil attach -nomount` is held
  exclusively by the disk-image process serving it.
- A kqueue `EVFILT_VNODE` filter with `NOTE_FUNLOCK` (`DispatchSource`'s
  `.funlock`) on the file fires within milliseconds of another process's
  `flock` on it going: by `LOCK_UN`, by the holder exiting, and by the holder
  being killed with `SIGKILL`. `man 2 kqueue` documents it as "the file was
  unlocked by calling flock(2) or close(2)". It fires for the VM process's
  release too: a build waiting on it between a suspend and an immediate
  resume was woken 3, 9 and 33 ms after it began to wait.

## What else the store's refusal looks like

On the suspended EFI clone, each followed by `kernova resume`:

| Store | Result |
|---|---|
| A third process holds a shared `flock` | Refused: `VZErrorDomain 2 → VZErrorDomain 2 → VZErrorDomain 50002`. Resumed on the next attempt once the lock was released. |
| Mode `000` | Refused, same wording: `VZErrorDomain 2 → VZErrorDomain 2 → NSPOSIXErrorDomain 13` |
| Same size, random bytes | Resumed |

A third process's shared `flock` on the macOS guest's `AuxiliaryStorage`
refused its start with the `EAGAIN` shape, and the start went through once the
lock was released.

## Method

1. Lock state from a probe run as a third process: a non-blocking shared
   `flock(2)` tried and released every millisecond on each file, each change
   logged with its time.
2. `kernova suspend` and `kernova resume` in a loop with no delay between
   them, each command's start and exit timed; 6 s of running between cycles.
3. Process lifetimes and disk activity from
   `/usr/bin/log show --predicate 'process CONTAINS "Virtualization.VirtualMachine" …'`,
   `launchservicesd`'s `CHECKIN`/`QUITTING` records and `runningboardd`'s
   assertion records.
4. The held lock: `python3 -c 'fcntl.flock(fd, LOCK_SH); sleep(…)'` on the
   file, started 0.3–0.5 s before the `kernova` command.
5. Attachment creation: a command-line program calling
   `VZDiskImageStorageDeviceAttachment(url:readOnly:)` on a 64 MB raw image
   and a 64 MB ASIF image (`diskutil image create blank --format ASIF`) while
   a second process held `flock(LOCK_EX)` on each.
6. The unlock event: a command-line program with a
   `DispatchSource.makeFileSystemObjectSource(fileDescriptor:eventMask:)` for
   `.funlock` on a scratch file, and three holders in turn, each taking
   `flock(LOCK_EX)` for a second and then unlocking, exiting, or sending
   itself `SIGKILL`.
