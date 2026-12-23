<p align="center">
  <img src="Kernova/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-256x256.png" alt="Kernova app icon" width="112">
</p>

<h1 align="center">Kernova</h1>

<p align="center">
  <b>A native Mac app for running macOS and Linux virtual machines on Apple silicon.</b>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-26%20or%20later-0A84FF?logo=apple&logoColor=white" alt="Requires macOS 26 or later">
  <img src="https://img.shields.io/badge/Mac-Apple%20silicon-0A84FF" alt="Requires a Mac with Apple silicon">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-FSL--1.1--ALv2-blue" alt="License: FSL-1.1-ALv2"></a>
</p>

Kernova creates, runs and organizes virtual machines with Apple's [Virtualization framework](https://developer.apple.com/documentation/virtualization). It suits anyone who tests software across macOS versions, needs a Linux desktop or server beside their Mac, or wants a machine to break and throw away.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/hero-dark.webp">
    <img src="docs/images/hero-light.webp" alt="Kernova's main window: a sidebar of macOS and Linux virtual machines with color tags, a folder and a smart group, beside the desktop of a running macOS guest" width="900">
  </picture>
</p>

## What you can do

### Install a guest without hunting for images

Pick a macOS version from 12.0.1 on, or Ubuntu, Debian, Fedora or Kali, and Kernova downloads it. You can also start from an IPSW or ISO of your own. On macOS 27, the wizard can create the guest's user account as well, so the first boot skips Setup Assistant.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/catalog-macos-dark.webp">
    <img src="docs/images/catalog-macos-light.webp" alt="The new VM wizard listing macOS versions to download, each with its build, size and release date" width="49%">
  </picture>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/catalog-linux-dark.webp">
    <img src="docs/images/catalog-linux-light.webp" alt="The new VM wizard listing Linux distributions to download: Ubuntu Desktop and Server, Debian, Fedora Workstation and Kali Linux" width="49%">
  </picture>
</p>

### Go back to a known state

Take a named snapshot of a VM while it is running, suspended or stopped, and revert to it as often as you like. With Ephemeral Mode on, a VM returns to its baseline snapshot every time it shuts down: install once, break it as you please, shut it down, and it is clean again.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/snapshots-dark.webp">
    <img src="docs/images/snapshots-light.webp" alt="A VM's Snapshots list with three named snapshots and their notes: one marked Current, one taken while the VM ran, and one marked as the Ephemeral Mode baseline" width="640">
  </picture>
</p>

### Work across the Mac and the guest

Copy and paste text, images, files and folders in both directions. Drop files onto a guest's display, and drag them back out onto your Mac. Share folders from your Mac, and pass USB accessories through to a running guest. The clipboard and drag and drop use a small [guest agent](#guest-agent) that Kernova installs from a disk it attaches.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/transfer-dark.webp">
    <img src="docs/images/transfer-light.webp" alt="The Transfers popover under the toolbar, showing a file being sent to a guest with its progress, speed and time remaining" width="600">
  </picture>
</p>

### Choose what each VM can reach

| Mode | What the guest reaches |
|---|---|
| **NAT** | The internet through your Mac, your Mac, and other VMs on the same network |
| **Host Only** | Your Mac and other VMs on the same network, but not your network or the internet |
| **Bridged** | Your network directly, like a separate machine |
| **None** | Nothing |

On NAT or Host Only, a VM can share a network with your other VMs, have one to itself, or join a named network you create for a group of them.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/network-dark.png">
    <img src="docs/images/network-light.png" alt="A VM's Network settings with the Mode menu open: Common, Isolated and named networks under NAT and Host Only, then Bridged with each interface, and None" width="640">
  </picture>
</p>

### Keep a library of machines

Sort VMs into folders, mark them with color tags, and save a filter as a smart group. Start, suspend, stop or restart a whole group at once. VMs keep running from the menu bar after you close the window, and a VM can start whenever Kernova opens.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/library-dark.webp">
    <img src="docs/images/library-light.webp" alt="The sidebar with a folder, a smart group and tagged VMs, and its filter menu open: filters by guest OS, state, network, tags and guest agent, grouping, sorting, and Save as Smart Group" width="420">
  </picture>
  <img src="docs/images/menu-bar.png" alt="Kernova's menu bar menu listing two running VMs, with Open Kernova and Quit Kernova" width="300">
</p>

### Script it

The `kernova` command-line tool, Shortcuts, AppleScript and `kernova://` links control what the app does. See [Automation](#automation).

```bash
kernova start Alpha
kernova wait Alpha --until agent
kernova snapshot take Alpha --name "before upgrade"
```

## Get Kernova

| You need | |
|---|---|
| **Mac** | Apple silicon, macOS 26 (Tahoe) or later. USB accessories, and creating a macOS guest's account, need macOS 27. |
| **macOS guests** | macOS 12.0.1 (Monterey) or later. macOS runs at most two macOS VMs at once. |
| **Linux guests** | A 64-bit Arm distribution |

Test builds go out through TestFlight, and there is no public download or invitation link. To run Kernova yourself, [build it from source](#build-from-source).

This page describes the current source. The [changelog](CHANGELOG.md) says what each release has, and what to do after updating.

## Features

### Creating VMs

- macOS from the latest version, a version in the catalog, an IPSW URL, or a file you have.
- Linux from Ubuntu, Debian, Fedora or Kali in the catalog, an image URL, or your own ISO. Kernova checks a catalog image against the checksum its distributor publishes. It can also boot a Linux kernel directly.
- For a macOS 27 guest, an Account step that creates the user, with automatic login and Remote Login if you want them. The password is never written to disk.
- Clone a VM, even while it runs, as a New Machine with its own identity and MAC address, or as an Exact Copy that keeps both along with its snapshots.
- Import a `.kernova` bundle by opening it or dragging it into the sidebar. Clones and imports on the same APFS volume share space with the original.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/creation-account-dark.png">
    <img src="docs/images/creation-account-light.png" alt="The new VM wizard's Account step, with fields for the macOS user's name and password and switches for automatic login and Remote Login" width="640">
  </picture>
</p>

### Running VMs

- Start, pause, suspend, restart and stop. Suspend saves the guest's memory to disk so you can resume it later. Stop asks the guest to shut down, and Force Stop ends a guest that won't.
- By default, closing the last window or pressing ⌘Q leaves VMs running in the menu bar. Quit Kernova (⌥⌘Q) suspends them first.
- Turn on Start when Kernova opens for a VM, and Open at Login for Kernova, to have a VM start with your Mac.
- A macOS guest can start in Recovery Mode.

### Display and keyboard

- Show a VM in the library window, in a window of its own, or full screen.
- The display can resize with its window, and HiDPI is supported.
- System shortcuts go to the guest never, only in full screen, or always.

### Snapshots and Ephemeral Mode

- Any number of named snapshots, with notes. One taken while a VM runs or is suspended includes its memory.
- A revert restores the disks and settings, and keeps the snapshot.
- On APFS, a snapshot shares space with the VM's disks and takes more only as they change.
- Ephemeral Mode returns a VM to its baseline snapshot at every shutdown. Restart and Suspend keep the session.
- Snapshots cover disks inside the VM's bundle. A VM with a writable external disk can be snapshotted only while it's stopped.

### Networking

- NAT, Host Only, Bridged or None, as in the table above.
- On NAT or Host Only, a VM joins the Common network, an Isolated network of its own, or a named network that you create for a group of VMs.
- A running VM can switch networks, except to or from None.
- Kernova shows the guest's IP address on NAT and Host Only as your Mac sees it. Your own network assigns a bridged guest's address, so Kernova shows none.

### Sharing with the guest

- Clipboard: text, rich text, images, files and folders, both ways. Copy across when you choose, with Copy to Mac and Copy to Guest, or turn on Automatic Clipboard Passthrough. Data crosses only when something reads the clipboard. The default limit is 2 GB, and you can raise it to 16 GB.
- Drag and drop: files dropped on the VM's display land in the guest's Downloads folder, and files dragged out of the guest are copied where you drop them on your Mac.
- Shared folders: the folders you choose, read-only or read-write.
- USB accessories: assign one to Kernova in the macOS Virtual Machine Accessories menu extra, then attach it to a running VM. Kernova remembers the pairing for next time.

### Disks, sound and serial console

- Add disks to a VM, and attach or eject disk images and ISOs while it runs. A new disk takes up space on your Mac as the guest writes to it.
- Guest audio plays through your Mac. The microphone is off until you turn it on for a VM.
- Kernova keeps a log of the serial console, and can expose the console as a Unix socket for tools such as `socat`.

### Library

- Filter, group, sort and search the sidebar by guest OS, state, network, tag and more.
- Save a filter as a smart group, or collect VMs in folders. Start, suspend, stop or restart a whole group at once.
- Mark VMs with color tags.

## macOS and Linux guests

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/linux-guest-dark.webp">
    <img src="docs/images/linux-guest-light.webp" alt="An Ubuntu Desktop guest in a window of its own, with the Files app open on its desktop" width="720">
  </picture>
</p>

The features above work with both kinds of guest, except where this table says otherwise:

| | macOS guests | Linux guests |
|---|---|---|
| **Clipboard sharing** | With the agent | With the session agent, on a GNOME desktop. Pasting files from the Mac also needs the `fuse3` package. |
| **Drop files in** | With the agent | With the session agent, for the user logged in to the desktop |
| **Drag files out** | With the agent | With the session agent, on a GNOME desktop, from Wayland apps |
| **HiDPI** | Yes | Yes. On GNOME the session agent sets the scale; elsewhere, set it in the guest. |
| **Shared folders** | Mount on their own. Can change while running if at least one stays shared. | You mount them. Can change only while stopped. |
| **Clone as New Machine** | macOS 13 or later | Yes |
| **Account setup** | macOS 27 or later | No |
| **Recovery Mode** | Yes | No |
| **Stop Anyway**, without waiting for apps | With the agent installed for everyone | No |

### Guest agent

The guest agent is a small helper that runs inside the VM. To install it, start the VM and choose **Virtual Machine → Install Guest Agent…**, which attaches an installer disk. Once installed, it updates itself to match Kernova.

- **macOS 12 or later:** run `install.command` from the disk and choose whether to install for yourself or for everyone. The agent also carries out Stop and Restart.
- **Linux with systemd:** run the command Kernova shows you. The **session agent** handles the clipboard, drag and drop and GNOME's scale. The **system service** keeps the agent connected while nobody is logged in. Install either or both.

With **Forward guest logs** on, the agent's own log records appear in Console on your Mac, under `app.kernova.guest`.

## Automation

| Use | For |
|---|---|
| [**Command line**](#command-line) | Shell scripts, with JSON output and defined exit codes |
| [**Shortcuts and Spotlight**](#shortcuts-and-spotlight) | Building workflows without code |
| [**AppleScript**](#applescript) | Script Editor, Automator and `osascript` |
| [**Links**](#links) | Opening a VM from a note, a browser or a script |

The first three can start and stop VMs, clone and import them, take and revert snapshots, change settings, and manage shared folders, networks and USB accessories.

### Command line

Install `kernova` from **Settings → Advanced**, which also offers completions for zsh, bash and fish.

```bash
kernova start Alpha
kernova wait Alpha --until agent
kernova ip Alpha --wait
kernova snapshot take Alpha --name "before upgrade"
kernova share add Alpha ~/Projects --read-only
kernova get Alpha memory --format json
```

A command starts Kernova hidden if it isn't running; `--no-launch` prevents that. `kernova --help` lists every command and exit code.

### Shortcuts and Spotlight

Kernova's actions appear in the Shortcuts app, where you pick a VM by name. They include Start Virtual Machine, Take Snapshot, Wait for Virtual Machine and Change Virtual Machine Setting. Actions that ask before they act have a Confirm Before switch, so a shortcut can run unattended. Spotlight finds your VMs by name.

### AppleScript

```applescript
tell application "Kernova"
    get name of every virtual machine whose state is running
    start virtual machine "Alpha"
    make new snapshot at virtual machine "Alpha" with properties {name:"Before the run"}
end tell
```

**File → Open Dictionary…** in Script Editor lists every command and property.

<details>
<summary><b>A longer example</b>, with waiting, cloning, settings and confirmation</summary>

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

### Links

- `kernova://open/Alpha` brings a running VM's display forward, and refuses when there is none.
- `kernova://reveal/Alpha` does the same, or selects the VM in the library when it has no display.

## Build from source

You need Xcode 27 and a Mac with Apple silicon.

```bash
git clone https://github.com/nicholas-lonsinger/kernova.git
cd kernova
make swift-toolchain   # installs the Swift toolchain that builds the Linux guest agent
open Kernova.xcodeproj
```

Choose the **Kernova** scheme and run it (⌘R). You don't need an Apple developer account, but how you sign the build decides what it offers:

| Signing | What you get |
|---|---|
| **Ad hoc**, the default | Everything except the `kernova` tool and the features in the last row |
| **Your development certificate** | Adds the `kernova` tool, and keeps macOS privacy permissions across rebuilds |
| **Certificate and authorized entitlements** | Adds Bridged, Host Only, isolated and named networks, the guest's IP address, and USB accessories |

To sign with your own team, copy [`Config/Local.xcconfig.example`](Config/Local.xcconfig.example) to `Config/Local.xcconfig` and follow its comments.

<details>
<summary><b>The entitlements</b></summary>

- `com.apple.vm.networking`, which Apple grants, enables Bridged, Host Only, isolated and named networks, and the guest's IP address.
- `com.apple.developer.networking.topology-observation` is also needed for the guest's IP address on macOS 27 or later. In Xcode it is **Network Topology Observation**.
- `com.apple.developer.accessory-access.usb` enables USB accessories. In Xcode it is **Claim USB Accessory**.

A build without one of these doesn't offer what it enables. Everything else works unchanged.

</details>

`make help` lists the build, test and lint commands. The [documentation index](docs/README.md) covers how Kernova is put together.

## Help and feedback

- **Found a bug or have an idea?** [Open an issue](https://github.com/nicholas-lonsinger/kernova/issues).
- **Found a vulnerability?** [Report it privately](https://github.com/nicholas-lonsinger/kernova/security/advisories/new). The [security policy](SECURITY.md) says what's in scope.
- **Want to contribute code?** Kernova doesn't accept outside contributions; [CONTRIBUTING.md](CONTRIBUTING.md) explains why.

## License

Kernova is source-available under the [Functional Source License (FSL-1.1-ALv2)](LICENSE). You can use, modify and redistribute it for any purpose except a competing commercial product or service. Each version becomes available under Apache 2.0 two years after it is released.
