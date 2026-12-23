<p align="center">
  <img src="Kernova/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-256x256.png" alt="Kernova app icon" width="112">
</p>

<h1 align="center">Kernova</h1>

<p align="center">
  <b>A native Mac app for running macOS and Linux virtual machines on Apple silicon.</b>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-26%20or%20later-000000?logo=apple&logoColor=white" alt="Requires macOS 26 or later">
  <img src="https://img.shields.io/badge/Mac-Apple%20silicon-000000" alt="Requires a Mac with Apple silicon">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-FSL--1.1--ALv2-blue" alt="License: FSL-1.1-ALv2"></a>
</p>

<p align="center">
  <a href="#get-kernova">Get Kernova</a> ·
  <a href="#features">Features</a> ·
  <a href="#macos-and-linux-guests">macOS and Linux guests</a> ·
  <a href="#automation">Automation</a> ·
  <a href="#build-from-source">Build from source</a> ·
  <a href="#help-and-feedback">Help</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/hero-dark.png">
    <img src="docs/images/hero-light.png" alt="Kernova's main window: a sidebar of macOS and Linux virtual machines with color tags, a folder and a smart group, beside the desktop of a running macOS guest" width="900">
  </picture>
</p>

Kernova creates, runs and organizes virtual machines with Apple's [Virtualization framework](https://developer.apple.com/documentation/virtualization). It suits anyone who tests software across macOS versions, needs a Linux desktop or server beside their Mac, or wants a machine to break and throw away.

- **Install without hunting for images.** Pick a macOS version from 12.0.1 on, or Ubuntu, Debian, Fedora or Kali, and Kernova downloads it.
- **Undo what went wrong.** Snapshots capture a VM running, suspended or stopped. Ephemeral Mode returns one to a clean baseline at every shutdown.
- **Work across the boundary.** Copy and paste, drag files both ways, share folders, and pass USB accessories through.
- **Decide who a VM can talk to.** Put it on NAT, Host Only or your own network, isolate it, or group VMs on a named network.
- **Script all of it.** Use the `kernova` command-line tool, Shortcuts, AppleScript or links.
- **Keep it contained.** Kernova runs in the App Sandbox. On disk, it reaches only its own data, your Downloads folder and the files you choose.

## Get Kernova

| You need | |
|---|---|
| **Mac** | Apple silicon, macOS 26 (Tahoe) or later |
| **macOS guests** | macOS 12.0.1 (Monterey) or later. macOS runs at most two macOS VMs at once. |
| **Linux guests** | A 64-bit Arm distribution |

Test builds go out through TestFlight, and there is no public download or invitation link. To run Kernova yourself, [build it from source](#build-from-source).

This page describes the current source. The [changelog](CHANGELOG.md) says what each release has, and what to do after updating.

### What needs more

Most features work on any supported Mac and guest. These need something else:

| Feature | Needs |
|---|---|
| Clipboard sharing, drag and drop, log forwarding | The [guest agent](#guest-agent) in the guest |
| USB accessories | macOS 27 or later on the Mac |
| Creating the macOS account during installation | macOS 27 or later on the Mac and in the guest |
| Bridged, Host Only, isolated and named networks; the guest's IP address; USB accessories | A build signed with [entitlements a provisioning profile authorizes](#build-from-source) |

## Features

### Create

- **macOS:** download the latest version, choose one from the catalog, paste an IPSW URL, or use a file you have.
- **Linux:** choose Ubuntu, Debian, Fedora or Kali, paste an image URL, or use your own ISO. Kernova checks a distribution's image against the checksum its distributor publishes. You can also boot a Linux kernel directly.
- **Skip Setup Assistant:** the wizard's Account step creates a macOS 27 guest's user, with automatic login and Remote Login if you want them. The password is never written to disk.
- **Clone:** make a **New Machine** with its own identity and MAC address, or an **Exact Copy** that keeps both along with its snapshots. You can clone a VM while it runs.
- **Import:** open a `.kernova` bundle or drag it into the sidebar. Clones and imports on the same APFS volume share space with the original.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/creation-account-dark.png">
    <img src="docs/images/creation-account-light.png" alt="The new VM wizard's Account step, with fields for the macOS user's name and password and switches for automatic login and Remote Login" width="640">
  </picture>
</p>

### Run

- **Start, pause, suspend, restart and stop.** Suspend saves the guest's memory to disk so you can resume it later. Stop asks the guest to shut down, and Force Stop ends a guest that won't.
- **Keep VMs running without a window.** By default, closing the last window or pressing ⌘Q leaves them running in the menu bar. **Quit Kernova** (⌥⌘Q) suspends them first.
- **Start with your Mac.** Turn on **Start when Kernova opens** for a VM, and **Open at Login** for Kernova.
- **View a VM your way:** in the library window, in a window of its own, or full screen. The display can resize with its window, and HiDPI is supported.
- **Choose where system shortcuts go:** to the guest never, only in full screen, or always.
- **Start in Recovery Mode** for macOS guests.

### Snapshots and Ephemeral Mode

- **Take as many named snapshots as you like**, with notes. One taken while a VM runs or is suspended includes its memory.
- **Revert as often as you like.** A revert restores the disks and settings, and keeps the snapshot.
- **Save space.** On APFS, a snapshot shares space with the VM's disks and takes more only as they change.
- **Turn on Ephemeral Mode** to return a VM to its baseline snapshot at every shutdown.

> [!TIP]
> For a clean test machine every time, install once, turn on Ephemeral Mode, then break the VM as you please. Shut it down and it is back at its baseline. Restart and Suspend keep the session.

Snapshots cover disks inside the VM's bundle. A VM with a writable external disk can be snapshotted only while it's stopped.

### Networks

| Mode | What the guest reaches |
|---|---|
| **NAT** | The internet through your Mac, your Mac, and other VMs on the same network |
| **Host Only** | Your Mac and other VMs on the same network, but not your network or the internet |
| **Bridged** | Your network directly, like a separate machine |
| **None** | Nothing |

With NAT or Host Only, a VM joins the **Common** network, an **Isolated** network of its own, or a **named network** that you create for a group of VMs. You can switch a running VM between networks, except to or from None.

Kernova shows the guest's IP address on NAT and Host Only as your Mac sees it. Your own network assigns a bridged guest's address, so Kernova shows none.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/network-dark.png">
    <img src="docs/images/network-light.png" alt="A VM's Network settings with the Mode menu open: Common, Isolated and named networks under NAT and Host Only, then Bridged with each interface, and None" width="640">
  </picture>
</p>

### Share with the guest

- **Clipboard:** text, rich text, images, files and folders, both ways. Copy across when you choose, with **Copy to Mac** and **Copy to Guest**, or turn on **Automatic Clipboard Passthrough**. Data crosses only when something reads the clipboard. The default limit is 2 GB, and you can raise it to 16 GB.
- **Drag and drop:** drop files on the VM's display and they land in the guest's Downloads folder. Drag files out of the guest onto your Mac.
- **Shared folders:** share the folders you choose, read-only or read-write.
- **USB accessories:** assign one to Kernova in the macOS **Virtual Machine Accessories** menu extra, then attach it to a running VM. Kernova remembers the pairing for next time.
- **Sound:** guest audio plays through your Mac. The microphone is off until you turn it on for a VM.
- **Disks:** add disks to a VM, and attach or eject disk images and ISOs while it runs. A new disk takes up space on your Mac as the guest writes to it.
- **Serial console:** Kernova keeps a log, and can expose the console as a Unix socket for tools such as `socat`.

### Organize

- **Filter, group, sort and search** the sidebar by guest OS, state, network, tag and more.
- **Save a filter as a smart group**, or collect VMs in **folders**. Start, suspend, stop or restart a whole group at once.
- **Mark VMs with color tags.**

## macOS and Linux guests

Everything above works with both, except where they differ here:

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

| Entitlement | Enables | How to get it |
|---|---|---|
| `com.apple.vm.networking` | Bridged, Host Only, isolated and named networks, and the guest's IP address | Apple grants it |
| `com.apple.developer.networking.topology-observation` | The guest's IP address on macOS 27 or later | Enable **Network Topology Observation** in Xcode |
| `com.apple.developer.accessory-access.usb` | USB accessories | Enable **Claim USB Accessory** in Xcode |

A build without one of these doesn't offer what it enables. Everything else works unchanged.

</details>

`make help` lists the build, test and lint commands. The [documentation index](docs/README.md) covers how Kernova is put together.

## Help and feedback

- **Found a bug or have an idea?** [Open an issue](https://github.com/nicholas-lonsinger/kernova/issues).
- **Found a vulnerability?** [Report it privately](https://github.com/nicholas-lonsinger/kernova/security/advisories/new). The [security policy](SECURITY.md) says what's in scope.
- **Want to contribute code?** Kernova doesn't accept outside contributions; [CONTRIBUTING.md](CONTRIBUTING.md) explains why.

## License

Kernova is source-available under the [Functional Source License (FSL-1.1-ALv2)](LICENSE). You can use, modify and redistribute it for any purpose except a competing commercial product or service. Each version becomes available under Apache 2.0 two years after it is released.
