# Kernova

**Native virtual machines for Apple Silicon — macOS and Linux guests on Apple's [Virtualization.framework](https://developer.apple.com/documentation/virtualization).**

![Platform](https://img.shields.io/badge/macOS%2026-Apple%20Silicon-000000?logo=apple&logoColor=white)
![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)
![AppKit](https://img.shields.io/badge/UI-pure%20AppKit-0A84FF)
![App Sandbox](https://img.shields.io/badge/App%20Sandbox-on-34C759)
[![License](https://img.shields.io/badge/license-FSL--1.1--ALv2-blue)](LICENSE)

[Highlights](#highlights) · [Features](#features) · [Automation](#automation) · [Requirements](#requirements) · [Building](#building-kernova) · [Docs](#documentation) · [License](#license)

Kernova is a native Mac app for fast, disposable macOS and Linux VMs — no third-party hypervisor, no kernel extensions, no licensing. A source list of machines, one-click lifecycle, and deep host integration: shared clipboard, drag-and-drop, shared folders, USB passthrough, audio, and an in-guest agent.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/hero-dark.png">
    <img src="docs/images/hero-light.png" alt="Kernova main window: a sidebar of VMs with color tags, a folder, and a smart group, beside a running macOS 27 guest's desktop in the detail pane" width="900">
  </picture>
</p>

## Highlights

| | macOS guests | Linux guests |
|---|:---:|:---:|
| **Install** from IPSW, version catalog, URL, or local file · ISO catalog, URL, or local ISO | ✅ | ✅ |
| **Account setup** during install — the first boot skips Setup Assistant (macOS 27) | ✅ | — |
| **Lifecycle** — start, stop, pause, resume, **suspend/restore**, force stop | ✅ | ✅ |
| **Snapshots** — live memory snapshots, instant copy-on-write, repeatable revert | ✅ | ✅ |
| **Ephemeral mode** — auto-revert to a baseline at every shutdown | ✅ | ✅ |
| **Clone** VMs and **import** `.kernova` bundles — instant APFS copies on the same volume | ✅ | ✅ |
| **Organize** the library — filter, group, sort, and search; **smart groups**, **folders**, color **tags** | ✅ | ✅ |
| **Headless** operation from the menu bar, **auto-start** at login | ✅ | ✅ |
| **Shared folders** over VirtioFS | ✅ | ✅ |
| **NAT**, **bridged**, **host-only** networking, with **isolated** and **named networks** | ✅ | ✅ |
| **Hot-plug** removable media (ISOs, disk images) | ✅ | ✅ |
| **USB passthrough** of host accessories | ✅ | ✅ |
| **Audio** out, opt-in **microphone** passthrough | ✅ | ✅ |
| **Serial console** log and Unix-socket relay | ✅ | ✅ |
| **Clipboard sharing** — text, rich text, images | ✅ | ✅ (GNOME) |
| **Clipboard sharing** — files, folders | ✅ | ✅ (GNOME, with fuse3) |
| **Drag-and-drop** files into the guest | ✅ | ✅ |
| **Drag-and-drop** files out of the guest | ✅ | ✅ (GNOME) |
| **Guest agent** with log forwarding to Console.app | ✅ | ✅ |
| **HiDPI** display | ✅ | ✅ (GNOME scales to match) |
| **Recovery Mode** boot | ✅ | — |
| **CLI**, **Shortcuts**, **AppleScript**, **`kernova:` links** | ✅ | ✅ |

## Features

### Virtual machines

| Feature | What it offers |
|---|---|
| **Creation wizard** | macOS from the latest IPSW, a version catalog, a URL, or a local file. Linux from a checksum-verified distribution catalog, an image URL with an optional SHA-256, or a local ISO — EFI/UEFI or direct kernel boot; the VM's settings show a downloaded image's **SHA-256** and what it was verified against. On a macOS 27 host installing macOS 27 or later, an optional **Account** step creates the guest's user — with automatic login and Remote Login if you want them — so the first boot lands past Setup Assistant; the password is never stored. |
| **Lifecycle** | Start, stop, restart, pause, resume, suspend, and restore — or **discard** a suspended VM's saved state. Stop and Restart ask the guest to shut down, and the guest decides: an app with unsaved work can hold it up. Stop Anyway doesn't wait for apps (a macOS guest whose agent is installed for everyone), and Force Stop ends a VM that won't stop. One-shot Start in Recovery Mode for macOS. |
| **Snapshots** | Named restore points with notes, taken running, suspended, or stopped — the first two capture memory too. Copy-on-write with the VM's own disks, so a snapshot is near-instant and adds little on disk. Revert is repeatable. |
| **Ephemeral mode** | Per-VM: every shutdown reverts to a chosen baseline snapshot, and turning the mode on can take that snapshot for you. A session cut short when Kernova quits unexpectedly reverts at the next launch. Suspend and Restart keep the session; a sidebar badge marks the throwaway VM. |
| **Clone & import** | Clone a VM stopped, suspended, paused, or running — as a **New Machine**, with its own machine identity and MAC address, or as an **Exact Copy** that keeps both, plus its saved state, snapshots, Ephemeral Mode, and display preferences. An Exact Copy never runs on the same network as its source at once, and runs beside it only when you start it anyway. A setting picks the default, and the Virtual Machine menu's second Clone item does the other. A guest running macOS 12 or earlier is cloned as an Exact Copy only. Import `.kernova` bundles by double-click or drag-and-drop — an instant APFS clone on the same volume. |
| **Library** | Filter the sidebar by guest OS, state, network, tag, guest agent, Ephemeral Mode, or snapshots; group it by guest OS, state, network, or tag; sort by name, date created, **last run**, or by hand. Save a filter as a **smart group**, gather VMs into **folders**, and mark them with color **tags**; a smart group or folder starts, suspends, stops, or restarts all its VMs in one action. **Search** by name with ⌘F. |
| **Headless** | A menu bar item keeps VMs running after you close the last window or press ⌘Q, and lists each one with its status. **Quit Kernova** from that item, or ⌥⌘Q, save-suspends them; sleep pauses, wake resumes. |
| **Auto-start** | Per-VM boot (or resume) whenever Kernova opens — with Open at Login, the Mac comes up with them running. |

> [!TIP]
> **Ephemeral mode** + a baseline snapshot gives you a clean test machine after every shutdown — install once, break it freely, shut down, repeat.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/creation-wizard-dark.png">
    <img src="docs/images/creation-wizard-light.png" alt="The VM creation wizard's Review Configuration step, summarizing the name, operating system, boot mode, and resources before creating the VM" width="720">
  </picture>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/creation-account-dark.png">
    <img src="docs/images/creation-account-light.png" alt="The creation wizard's optional Account step, creating the guest's user with automatic login so the first boot skips Setup Assistant" width="720">
  </picture>
</p>

### Virtual hardware

| Device | What it offers |
|---|---|
| **Storage** | **ASIF** sparse disks at near-native SSD speed, used vs. allocated size per disk, extra disks with per-disk read-only and drag-to-reorder boot order. |
| **Removable media** | ISOs and disk images **hot-plugged** and ejected while the VM runs. |
| **USB accessories** | On a macOS 27 host, a USB device you assign to Kernova in the **Virtual Machine Accessories** menu extra **passes through** to a running guest — from **Virtual Machine → USB Device** or `kernova usb attach`. Kernova **remembers** the pairing and passes the device through again when you plug it in and when the VM starts. Forget one in the Sharing settings or with `kernova usb forget`. |
| **Shared folders** | Host folders over **VirtioFS**, read-only or read-write. A running macOS guest takes share changes **live**, as long as one share stays in place throughout. |
| **Display** | Resolution presets or custom size, **HiDPI**, size-to-fit at startup, live auto-resize. Inline, pop-out window, or **fullscreen** per VM; flip between the live display and its settings while running — settings that apply at boot lock, the rest stay live. |
| **Input** | Mac or USB keyboard and pointer, picked by guest version or chosen per macOS VM. Per-VM choice of when **system hot keys** reach the guest: never, in full screen, or always — live-switchable. |
| **Audio** | Guest audio to the host, on by default. **Microphone** passthrough opt-in per VM, off by default. |
| **Network** | **NAT** and **Host Only**, each on its **Common** network, an **Isolated** network of the VM's own, or a **named network** shared only by the VMs you put on it · **Bridged** to a chosen interface or Automatic · None. A running or paused VM switches networks without a restart, except to or from None. Live **IP address** readout on NAT and Host Only — the address this Mac last saw the guest use; a guest bridged to your network gets its address there, so Kernova shows none. Persistent, editable **MAC address** with one-click regeneration and a duplicate warning; a VM never starts on a network where another VM already uses its address, and the refusal offers the fixes that apply. |
| **Serial** | Size-capped `serial.log` in the bundle, plus an opt-in **AF_UNIX socket** relay for `socat` / `nc -U`, hot-toggleable. |

> [!NOTE]
> **Bridged**, **Host Only**, **Isolated** and **named networks**, and the guest **IP address** need `com.apple.vm.networking`, a capability Apple grants; on a macOS 27 host the IP address also needs `com.apple.developer.networking.topology-observation`. **USB accessories** need `com.apple.developer.accessory-access.usb`, which any App ID can enable in Xcode as *Claim USB Accessory*. Each must be authorized by a provisioning profile, so a build without one doesn't offer what it enables, and everything else works unchanged.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/vm-settings-dark.png">
    <img src="docs/images/vm-settings-light.png" alt="The details pane's overview cards for a running macOS VM: General, System, Storage, Network with the guest's IP address, Sharing, and Snapshots" width="720">
  </picture>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/network-dark.png">
    <img src="docs/images/network-light.png" alt="A VM's Network settings with the Mode menu open: NAT and Host Only each list their Common network, an Isolated network, and named networks; Bridged lists Automatic and each interface" width="680">
  </picture>
</p>

### Guest integration

| Feature | What it offers |
|---|---|
| **Guest agent** | A lightweight in-guest helper that clipboard sharing, drag-and-drop, and log forwarding run through — **Install Guest Agent…** attaches its installer disk, and an installed agent updates itself when Kernova bundles a different one. In a **macOS** guest it installs just for you or for everyone, handles Stop and Restart, and shows the connection and what's shared in its own menu bar item. In a **Linux** guest with systemd it installs as a session agent, a system service, or both; the session agent carries clipboard sharing and drag-and-drop, and on GNOME sets the interface scale for HiDPI. Talks to the host over **vsock**; a sidebar icon flags an agent that needs attention. |
| **Clipboard sharing** | Text, rich text, images, files, and folders, both ways, with a macOS guest, and with a Linux guest on a GNOME desktop through the session agent of the user at the guest's screen, which pastes the Mac's files from a folder it mounts with FUSE: a file crosses as the guest reads it and a folder whole when the guest first opens it, a file whose size changes on the Mac after it's copied doesn't paste until it's copied again, and as with a copy in Files, an image file pastes as a file, not as its picture. **Edit → Copy Guest Clipboard to Mac** (⌃⇧⌘C) and **Copy Mac Clipboard to Guest** (⌃⇧⌘V), also in the toolbar, offer one clipboard to the other as it stands at the click, and opt-in **Automatic Clipboard Passthrough** offers each copy as you make it. Either way, bytes cross only when something asks for them, up to a ceiling (2 GB default): a paste, or an app reading the clipboard, as a GNOME desktop does with a Mac copy's text or image as soon as it's offered. What hasn't crossed goes once the source copies again. Passwords stay in memory; transient content is skipped. |
| **Drag-and-drop** | Drop files and folders from Finder, or items from apps such as Photos and Mail, onto the display; they land in the Downloads folder of the user at the guest's screen, never overwriting — on Linux the folder `xdg-user-dir DOWNLOAD` names, through that user's session agent. Kernova's menu bar item, while it's on, and the VM window's Transfers button show their progress, with Cancel, and the guest's agent shows them where they landed: in the Finder, or on Linux in the desktop's file manager. Drag files and folders out of a macOS guest's display, or a Linux guest's from Wayland apps on a GNOME desktop, onto the Mac, and from a macOS guest also its apps' items such as photos and Mail attachments; they are copied where you drop them, crossing only once a destination asks. |
| **Log forwarding** | Opt-in, live-toggleable: the guest agent's own log records appear in **Console.app** under `app.kernova.guest` — a macOS agent's `os.Logger` records, a Linux agent's own records but not the rest of the guest's journal. |

### The app

Pure AppKit in the **Liquid Glass** design language — a source-list sidebar with drag reordering and inline rename, a customizable toolbar, and a delete sheet that offers to trash a VM's external attachments with it. **File → Check Config Files…** lists every config file Kernova can't read and repairs the ones it can.

| Settings pane (⌘,) | Holds |
|---|---|
| **General** | Open at Login · continue running in the menu bar |
| **Reminders** | Menu bar quit reminder · duplicate machine ID question · Ephemeral Mode settings banner · guest agent install reminder, app-wide and per VM · reset all reminders |
| **Clipboard** | Maximum paste size |
| **Keyboard** | The clipboard shortcuts Kernova reserves (⌃⇧⌘C, ⌃⇧⌘V), each on or off |
| **Networks** | Named NAT and Host Only networks — create, rename, and delete them, and see which VMs are on each |
| **Tags** | Create, rename, recolor, and delete tags |
| **Advanced** | Always show advanced options — the ⌥-revealed context-menu items · offer to start duplicate machine IDs anyway · clone as New Machine or Exact Copy · install the CLI and shell completions |

## Automation

Four surfaces, one library, the same verbs.

| Surface | What it offers |
|---|---|
| **Shortcuts & Spotlight** | App Intents for the lifecycle (start, stop, pause, resume, suspend, restart, cancel a restart, wait for a state, open, cancel guest setup), the library (search, import, clone, cancel a copy, rename, delete), snapshots (take, find, revert, rename, notes, delete), named networks (create, find, rename, delete), shared directories (find, add, remove), USB accessories (find, attach, detach, and find or forget the ones a VM remembers), reading or changing any of a VM's settings, starting, suspending, stopping or restarting every VM in a smart group or folder, reading state, IP, or disks, and quitting Kernova — each VM and group a typed entity you pick by name. |
| **AppleScript** | A scripting dictionary for Script Editor and Automator: the lifecycle verbs, `reveal`, and cancelling a restart or guest setup; the library (clone with `duplicate`, import, cancel a copy, rename, delete); each VM's state, resources, storage disks, guest agents, tags, and IP address, with its name settable; reading or changing any of a VM's settings, several at once with `change`; each VM's snapshots (take, read, revert, rename, notes, delete); each VM's shared directories (read, add, remove); USB accessories (read, attach, detach, and read or forget the ones a VM remembers); named networks to make, rename, and delete; and the library's smart groups and folders, with the VMs in each, which `start`, `suspend`, `stop`, and `restart` act on as a whole. |
| **Kernova CLI** | Bundled at `Contents/Helpers/kernova`; **Settings → Advanced → Install…** links it into a folder on your `PATH`. Lifecycle — `start`, `stop`, `suspend`, and `restart` also for every VM in a smart group or folder — cancelling a restart or guest setup, `open` and `reveal` to bring a VM forward, the library (list with filters and sorting, groups, info, clone, import, cancel a clone or import still being written, rename, delete, show in the Finder), settings read/write, snapshots (list, take, revert, rename, notes, delete), shared folders, USB accessories, named networks, `wait`, and `--format json` for scripts. Shell completions for zsh, bash, and fish. |
| **URL scheme** | Clickable links from a browser, a note, or a script. `kernova://open/<name>` brings a running VM's display forward and refuses when it has none; `kernova://reveal/<name>` never refuses — the display when there is one, the VM's library row otherwise. |

```bash
kernova start Alpha
kernova wait Alpha --until agent
kernova ip Alpha --wait
kernova snapshot take Alpha --name "before upgrade"
kernova share add Alpha ~/Projects --read-only
kernova get Alpha memory --format json
```

A verb launches Kernova hidden when it isn't running; `--no-launch` refuses instead. `kernova --help` lists every verb and the exit codes a script branches on, and `kernova <verb> --help` that verb's flags.

<details>
<summary><b>AppleScript idioms</b> the dictionary alone doesn't show</summary>

```applescript
tell application "Kernova"
    -- A name matches without regard to case; a `whose` test filters the library.
    get name of every virtual machine whose state is running

    -- `IP address` is `missing value` until Kernova sees the guest use one —
    -- never, while the guest is bridged to your network.
    start virtual machine "Alpha"
    repeat until IP address of virtual machine "Alpha" is not missing value
        delay 1
    end repeat

    -- `duplicate` answers the clone once its copy has finished, and `make` the
    -- snapshot it took, each by its id, which a rename leaves alone.
    set build to duplicate virtual machine "Template" as new machine
    set name of build to "Build 42"
    set checkpoint to make new snapshot at build with properties {name:"Before the run"}

    -- A setting's value is a number, a boolean, a constant or text, as the
    -- setting takes; `change` sets several of a VM's settings together, or none.
    set value of setting "cpus" of build to 4
    change {setting "memory" of build, setting "audio.input" of build} to {8, true}
    if value of setting "memory" of build ≥ 8 then beep

    -- A revert, a delete, a cancel, a stop that discards guest state, and a
    -- change that asks first, such as turning on Ephemeral Mode, refuse without
    -- `with confirmation`, which `set` can't carry. Once compiled, AppleScript
    -- shows `to true` as `with to`.
    change setting "ephemeral" of build to true with confirmation
    revert to checkpoint with confirmation
    delete build with confirmation

    -- AppleScript gives up on a reply after two minutes unless told otherwise.
    with timeout of 600 seconds
        stop virtual machine "Alpha" method force with confirmation
    end timeout
end tell
```

**File → Open Dictionary…** in Script Editor lists every verb, parameter, and property.

</details>

## Requirements

| Machine | Supported |
|---|---|
| **Host** | macOS 26 (Tahoe) or later · Apple Silicon |
| **macOS guests** | macOS 12.0.1 (Monterey) and later, including the guest agent |
| **Linux guests** | ARM64 — Ubuntu, Debian, Fedora, and Kali from the catalog, or any image of your own |

## Building Kernova

Kernova builds from source with **Xcode 27** and **Swift 6**. After cloning:

```bash
make swift-toolchain         # the swift.org toolchain the app build cross-builds the Linux guest agent with
brew install shellcheck gh   # `make lint` runs shellcheck; `make attest` posts its status through gh
```

Then open `Kernova.xcodeproj`, pick the `Kernova` scheme, and run (⌘R). `make` alone lists every build, test, format, and lint target; `make test-linux` and `make dead-code` name what else they need when it is missing.

Every `xcodebuild` build and test goes through the `Makefile` (`make help`). Build settings live in `Config/` — `Base.xcconfig` project-wide, `Config/Targets/<Target>.xcconfig` per target. Lint is `Tools/lint.sh`, which `make lint` runs. Each of those files explains itself in its own header.

> [!IMPORTANT]
> **Debug needs no Apple account** — it signs ad-hoc, so a fresh clone builds and runs as-is, minus the features a provisioning profile authorizes and the `kernova` CLI, which reaches the app through an app group an ad-hoc signature doesn't get. With a development certificate, point Debug at it via a gitignored `Config/Local.xcconfig` (from `Config/Local.xcconfig.example`) so privacy grants survive rebuilds and the CLI works. **Distributing** a build needs a paid membership and a distribution identity.

The app's entitlements are `Kernova/Resources/Kernova.entitlements` — the shipping set, each key's reason beside it — and `Kernova.Development.entitlements`, the default: the same set minus the restricted keys, which a signature without an authorizing profile cannot carry. Release, and so every archive, signs with the shipping set; `Config/Local.xcconfig.example` shows how to opt Debug into it.

### Testing

```bash
make test
```

Runs every test target via the test plan — [Swift Testing](https://developer.apple.com/documentation/testing/) against protocol-based mocks.

## Documentation

| Read | For |
|---|---|
| [CLIPBOARD.md](docs/CLIPBOARD.md) | The clipboard subsystem's principles |
| [NETWORKING.md](docs/NETWORKING.md) | Networking principles |
| [docs/README.md](docs/README.md) | The full index |

## Contributing and security

Bug reports and feedback are welcome as [issues](https://github.com/nicholas-lonsinger/kernova/issues). Outside code contributions aren't being accepted yet — [CONTRIBUTING.md](CONTRIBUTING.md) explains why. Report vulnerabilities privately through [GitHub's advisory form](https://github.com/nicholas-lonsinger/kernova/security/advisories/new); [SECURITY.md](SECURITY.md) describes what's in scope.

## License

Kernova is **source-available** under the [Functional Source License (FSL-1.1-ALv2)](LICENSE): use, modify, and redistribute it for any purpose **except** a competing commercial product or service. Internal use, non-commercial education, and non-commercial research are explicitly permitted. Each release converts to Apache 2.0 two years after publication.
