# Mutter publishes a Wayland drag as `XdndSelection` when it starts, so a windowless X11 client can read its files; Escape ends it, sent from the Mac too

**Date:** 2026-12-21 · **Host:** macOS 27.3, Debug builds of Kernova · **Guests:** clones of testing-pool VMs, each on its default GNOME session, auto-logged in on the VM's display

| Guest | Session | Files |
|---|---|---|
| Ubuntu 26.04.1 LTS | GNOME Shell 50.1 on Wayland, `libmutter-18-0` 50.1-0ubuntu2.6 | Nautilus 50.2.2 |
| Ubuntu 24.04.5 LTS, product run only | GNOME Shell 46.0 on Wayland | not recorded |
| Fedora Linux 45 Workstation | GNOME Shell 51.2 on Wayland, `mutter-51.2-1.fc45` | Nautilus 51.2 |

This supersedes section C, and the open question on `XdndSelection`, of
[the background clipboard note](2026-12-06-linux-background-clipboard.md): a drag has a route, though no
specification or GNOME documentation describes it.

## Findings

- **Source, Mutter 50.1 and 51.1.** `data_device_start_drag` sets the owner of `META_SELECTION_DND` as the drag starts
  ([`src/wayland/meta-wayland-data-device.c`](https://github.com/GNOME/mutter/blob/51.1/src/wayland/meta-wayland-data-device.c)),
  and `notify_selection_owner` then claims the X11 selection `XdndSelection` on Mutter's own window
  ([`src/x11/meta-x11-selection.c`](https://github.com/GNOME/mutter/blob/51.1/src/x11/meta-x11-selection.c)). The request
  handler there serves `TARGETS` and each type to any requestor, with no check of focus or of a surface under the
  pointer.
- **Observed: every drag was seen and read.** A client whose only window was never mapped got an XFixes owner
  notification for each of 12 drags from Files on each guest, and read `text/uri-list` while the button was held: a
  file, several files, a folder, and a name with spaces and an accent. The list was read 22 to 56 ms after Files'
  `wl_data_device.start_drag`.
- **Observed: reading does not disturb the drag.** A drop into a folder after the read moved the file, on both.
- **Observed: Escape cancels.** Files received `wl_data_source.cancelled` 10 to 33 ms after the key, no file moved,
  and the next request for `TARGETS`, at most 0.1 s later, was refused. **Source:** the drag's key handler takes
  `CLUTTER_KEY_Escape` and unsets the selection's owner (`drag_grab_key`, the same file).
- **Observed: the Mac can send that Escape.** A constructed `NSEvent` key-down and key-up (key code 53) passed to
  `VZVirtualMachineView`'s `keyDown(with:)` and `keyUp(with:)` cancelled a held drag on both guests with Finder the active
  app and the VM's window not key. `VZVirtualMachineView.h` says nothing about constructed events.
- **No event marks a drag's end, and a finished drop can look live.** `notify_selection_owner` acts only on a new owner
  (source). After a drop completed inside the guest, Ubuntu refused the next request; Fedora went on serving the
  finished drag's list, in 2 of 2 drops, for the 6 s watched after the second. After Escape both refused. So a refusal shows a drag
  is over, and an answer does not show one is live.
- **A press under about 0.15 s starts no drag in Files.** With 0.03 s from press to movement and 0.12 s to the screen's
  edge, Files sent no `start_drag` in 18 tries on Ubuntu and 3 on Fedora; with 0.1 s and 0.25 s it did every time.
- **Firefox (Ubuntu) offers a dragged web image as an address:** `text/uri-list` held its `http` URL, beside
  `application/x-moz-file-promise` and image types.

- **Observed: an X11 application's drag is its own, and the Mac's Escape does not end it.** With Files run under
  `GDK_BACKEND=x11` on Ubuntu 26.04.1, `XdndSelection` announced the drag and gave its files, but after the Escape its list was
  never refused, the drag icon stayed, and the button's release dropped the file at the display's edge, in 3 of 3 drags.
  On Fedora the list was never refused either, 3 of 3. **Source, Mutter 46.0, 50.1 and 51.1:** the window
  `_NET_SUPPORTING_WM_CHECK` names (`init_leader_window`,
  [`src/x11/meta-x11-display.c`](https://github.com/GNOME/mutter/blob/51.1/src/x11/meta-x11-display.c)) and the one that owns a
  Wayland drag's `XdndSelection` are created on one X connection, so an owner whose id differs from that window's outside the
  server's resource-id mask is an application's.
- **Observed: a guest drag released past the display drops at its edge.** On a Kernova build with no drag out for Linux,
  Files' drag released over a Finder window left the file on Ubuntu's desktop at the display's right edge: moved from
  Wayland Files, copied from X11 Files, 3 of 3 each.
- **Observed: GNOME 46 behaves the same for a Wayland application's drag.** On Ubuntu 24.04.5 a product build read, cancelled
  and copied out 3 of 3 drags from Files; in the one whose log was kept, the list was refused 47 ms after the Escape.

## How other products do it

Read on this date from source and vendor pages; none was run.

- **open-vm-tools** 13.1.10 shows an Xwayland window under the pointer, injects pointer events through `/dev/uinput`, opened
  by a setuid-root helper, reads the drag there as XDND, and ends it with a faked release
  ([`dndUIX11.cpp`](https://github.com/vmware/open-vm-tools/blob/stable-13.1.10/open-vm-tools/services/plugins/dndcp/dndUIX11.cpp)).
  Broadcom's [KB 320995](https://knowledge.broadcom.com/external/article/320995) says drag and drop does not work with Wayland.
- **VirtualBox** 7.2's guest service returns `VERR_NOT_SUPPORTED` on Wayland and Xwayland sessions
  ([`draganddrop.cpp`](https://github.com/VirtualBox/virtualbox/blob/VBox-7.2/src/VBox/Additions/x11/VBoxClient/draganddrop.cpp)).
- **spice-gtk**, which virt-manager and GNOME Boxes use, handles file transfer toward the guest only
  ([`channel-main.c`](https://gitlab.freedesktop.org/spice/spice-gtk/-/blob/master/src/channel-main.c)).
- **Parallels** documents a fix for dragging files from an Ubuntu VM to the Mac ([KB 130993](https://kb.parallels.com/en/130993))
  without naming the session; its mechanism is not public.

## Method

1. A Python client using only the standard library connected to `DISPLAY` with the `XAUTHORITY` cookie, in a unit started by
   `systemd-run --user -p PartOf=graphical-session.target -p After=graphical-session.target`. It made one unmapped
   `InputOnly` window, called `XFixesSelectSelectionInput` on `XdndSelection`, and on each notification converted `TARGETS` and
   then `text/uri-list`; then it converted `TARGETS` every 0.1 s until refused.
2. A second script made an absolute pointer and a keyboard through `/dev/uinput`, as root, and played moves, presses and
   keys. Icon positions came from a Shift+Print screenshot.
3. Files ran as a user unit with `WAYLAND_DEBUG=client`, so its journal timed `start_drag`, `cancelled`, `dnd_drop_performed`
   and `dnd_finished` on the same monotonic clock as both scripts.
4. For the Mac's Escape, a throwaway build of Kernova sent the key to each display on a Darwin notification while the
   guest's scripted drag was held and Finder was frontmost.
5. The X11, edge-release and GNOME 46 drags were made by hand-paced pointer input on the Mac over the VM's display, against
   Kernova builds with and without this route; `xlsclients` and `_NET_CLIENT_LIST` confirmed which windows were X11.

## Not covered

- Why the Escape does not end an X11 application's drag, and whether one from a keyboard does.
- Desktops other than GNOME, GNOME before 46, and GNOME sessions on Xorg.
- A list long enough for an `INCR` answer.
