# Mutter takes a display scale over `DisplayConfig` at once, and derives a new mode's from the `scaling-factor` key

**Date:** 2026-12-23 · **Host:** macOS 27.3, a Debug build of Kernova · **Guests:** clones of testing-pool VMs, auto-logged in, display 1280 × 800 with HiDPI on (2560 × 1600 pixels), Automatically resize with window off

| Guest | GNOME Shell | Mutter package | Session |
|---|---|---|---|
| Ubuntu 24.04.5 LTS | 46.0 | `46.2-1ubuntu0.24.04.18` | Wayland, then X11 |
| Ubuntu 26.04.1 LTS | 50.1 | `50.1-0ubuntu2.6` | Wayland; it has no X11 session |
| Fedora 45 Workstation | 51.2 | `51.2-1.fc45` | Wayland; it has no X11 session |

`org.gnome.Mutter.DisplayConfig` is described only in Mutter's source, read here at tags 46.2, 50.1 and 51.2:
`data/dbus-interfaces/org.gnome.Mutter.DisplayConfig.xml` and `src/backends/meta-monitor-manager.c`.

## Findings

- **Observed: an apply lands at once.** `ApplyMonitorsConfig` with method 1, temporary, took the display from scale 1 to
  2 with no resize or login on every guest and session above. `MonitorsChanged` followed each apply.
- **Observed: the same signatures everywhere.** `GetCurrentState` answers
  `ua((ssss)a(siiddada{sv})a{sv})a(iiduba(ssss)a{sv})a{sv}` on all three. 50.1 and 51.2 add the monitor properties
  `color-mode` and `rgb-range`, and report `supports-changing-layout-mode`; 46.2 does neither.
- **Source: a request states the whole configuration.** A monitor property it leaves out takes its default. A
  `layout-mode` in it is an error where the mode cannot be changed.
- **Source: method 2, persistent, asks the user.** It puts up GNOME's keep-these-settings dialog and restores the previous
  configuration unless that is answered. Only a yes writes `monitors.xml`. **Observed:** a persistent apply of scale 1
  that a temporary one of scale 2 followed within 0.2 s was at 2 still 25 s later (22 s on X11), with `monitors.xml`
  unwritten: a later apply cancels both the dialog's effect and its timeout.
- **Observed: Mutter refuses a scale the mode has no room for**, changing nothing: `InvalidArgs`, "Scale 2 not valid for
  resolution 800x600".
- **The serial does not count applies.** It stayed the same through every apply on Wayland and through every scale-only
  apply on X11, and rose with each mode change made by `xrandr`. **Source:** it rises when Mutter rereads the hardware,
  and a request naming an older one is refused. The interface's description does not say when it changes.
- **A new mode's scale comes from the `scaling-factor` key, and is 1 without it.** Mutter falls back to the display's
  physical size, and to 1 for a display that reports none; Virtualization's does not (`virtio_gpu`: `features: … -edid`,
  vendor and product `unknown`).
  - **Observed, a mode set by `xrandr` on X11, GNOME 46:** with the key unset, each of 5 changes came up at 1 and was at 2
    after the agent's apply, 7 to 15 ms between the two signals; with the key at 2, each of 4 came up at 2.
  - **Observed, login without `monitors.xml`, all three guests:** with the key unset the agent found scale 1 and applied 2;
    with the key at 2 it found 2 and applied nothing.
- **Observed: GNOME Shell restarting on X11** gives up the bus name and takes it again 0.1 s later, at the scale it
  derives anew.

## Method

A PyGObject script in the guest read `GetCurrentState`, sent `ApplyMonitorsConfig`, and logged the state with the time at
each `MonitorsChanged`. The agent's side is its own log, `journalctl --user -u kernova-agent.service`. `monitors.xml` was
moved aside for the login runs. Not run: a resize of the VM's window, and any look at the screen.
