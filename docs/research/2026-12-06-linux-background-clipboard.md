# A background process reads and owns a GNOME session's clipboard only through routes Mutter does not document; Plasma and Sway give it `ext-data-control-v1`; no documented route reports a drag leaving the display

**Date:** 2026-12-06 · **Host:** MacBookPro18,4 (M1 Max), macOS 27.2.1 (26B131), a Debug build of Kernova · **Guests:** two clones of testing-pool VMs, each auto-logged in as `pbear` (uid 1000) and reached over SSH:

| Guest | Kernel | Session | Compositor | Xwayland | systemd | Clients used |
|---|---|---|---|---|---|---|
| Ubuntu 26.04.1 LTS | 7.0.0-44-generic | GNOME Shell 50.1 on Wayland | Mutter 50.1 (`libmutter-18-0` 50.1-0ubuntu2.5) | 24.1.10 | 259.9 | wl-clipboard 2.2.1, xclip 0.13, xsel 1.2.1, Python 3.14.4, xdg-desktop-portal 1.21.1, xdg-desktop-portal-gnome 50.0 |
| Fedora Linux 45 Workstation | 7.3.6-300.fc45.aarch64 | GNOME Shell 51.1 on Wayland | Mutter 51.1 | 24.1.15 | 262.2 | wl-clipboard 2.3.0, xclip 0.13, xsel 1.2.1, Python 3.15.2 |
| the same Fedora clone, with `plasma-workspace` installed and the auto-login session set to `plasma` | 7.3.6-300.fc45.aarch64 | Plasma 6.8.4 on Wayland | KWin 6.8.4 | 24.1.15 | 262.2 | the same |

Every statement below is marked **documented** (a specification, vendor documentation or a maintainer's statement, with its URL), **source** (the compositor's code at a release tag, which states what the build does and promises nothing), or **observed** (on the builds above, by the commands under *Method*).

The Wayland-native side of every observation is `wl-copy` and `wl-paste`, and the X11 comparison clients are `xclip` and `xsel`: stand-ins for applications. No application's own Copy or Paste was exercised; *Unknown* lists what that leaves open.

## Summary

- **GNOME, X11 through Xwayland — observed to work, documented nowhere.** A never-mapped X11 window in a systemd user unit shaped like the agent's received an XFixes notification for every copy `wl-copy` made, read text, HTML, a PNG, `text/uri-list`, `x-special/gnome-copied-files` and a 48 MiB payload, and owned CLIPBOARD so `wl-paste` read the same kinds back, with no X11 window focused or existing. No specification or GNOME documentation describes the bridge. KWin and wlroots refuse the same read on purpose.
- **The X11 route held only under conditions on Mutter 51.1.** An X11 owner answering with INCR in chunks of 262,144 bytes or less delivered only its first chunk to `wl-paste`, every time; `xsel` reproduced it. Chunks of 300,000 bytes to 4 MiB delivered everything, but 2 of 3 runs at 786,432 bytes never reached end-of-file. Mutter 50.1 delivered every size.
- **GNOME Shell empties the clipboard when the screen locks** (source, and observed on both builds), and Mutter's clipboard manager reads the best text type, or the best image type, from every new owner at once (source, and observed).
- **GNOME's documented route is the RemoteDesktop portal**, whose `Start` waits for the user's answer to a dialog; the agent's D-Bus client does not pass file descriptors, which the portal's clipboard reads and writes use. Mutter's own `org.gnome.Mutter.RemoteDesktop` answered a user unit with no prompt and carried text both ways, and its interface file calls it private with no compatibility promised.
- **Plasma 6.8.4 — documented and observed.** KWin advertised `ext_data_control_manager_v1` to the user unit; a client with no surface saw every selection change, read every kind and the 48 MiB payload, owned the selection, and kept working with the screen locked.
- **A drag leaving the display — no documented route.** Wayland's drag events go only to the client whose surface the pointer is over, `ext-data-control-v1` carries selections only, and XDND defines a source and a target and no observer.
- **Cost.** A client speaking X11 over the socket with no Xlib or xcb did all of the above with 16 requests, 5 events and the Xauthority file; a client speaking Wayland with no libwayland did the Plasma checks with 10 requests, 9 events and descriptor passing.

## A. GNOME on Wayland

### A1. The unit's environment, and Xwayland

- **Observed, both guests:** a `systemd-run --user` unit with `PartOf=graphical-session.target` and `After=graphical-session.target` had `DISPLAY=:0`, `WAYLAND_DISPLAY=wayland-0`, `XAUTHORITY=/run/user/1000/.mutter-Xwaylandauth.<6 characters>`, `XDG_RUNTIME_DIR=/run/user/1000` and `DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus`. An SSH shell had `XDG_RUNTIME_DIR` and `DBUS_SESSION_BUS_ADDRESS` and neither display variable.
- **Observed at login.** A unit with the agent's `[Unit]` and `[Service]` lines, started by an XDG autostart entry running `systemctl --user start`, had all five variables in its first line of output. A second unit, enabled in `default.target`, read `systemctl --user show-environment` every 100 ms from boot:

  | Guest | Uptime, `DISPLAY`, `WAYLAND_DISPLAY`, `XAUTHORITY` first in the manager's environment | Uptime, autostarted unit's first line | `graphical-session.target` then |
  |---|---|---|---|
  | Fedora 45, GNOME | 14.97 s | 15.59 s | `active` |
  | Ubuntu 26.04.1 | 16.16 s | 16.64 s | `active` |
  | Fedora 45, Plasma (`WAYLAND_DISPLAY=wayland-1`, `XAUTHORITY=/run/user/1000/xauth_<6 characters>`) | 14.63 s | 16.02 s | `active` |

  `XDG_RUNTIME_DIR` and `DBUS_SESSION_BUS_ADDRESS` were in the first read on each.
- **Source:** Mutter exports `DISPLAY`, `XAUTHORITY` and `WAYLAND_DISPLAY` itself, through `org.gnome.SessionManager.Setenv` or `UpdateActivationEnvironment` (`set_gnome_env`, [`src/wayland/meta-wayland.c`](https://github.com/GNOME/mutter/blob/51.1/src/wayland/meta-wayland.c)), and writes the authority file, its entries named `MIT-MAGIC-COOKIE-1` and filled from `getrandom` ([`src/wayland/meta-xwayland.c`](https://github.com/GNOME/mutter/blob/51.1/src/wayland/meta-xwayland.c)).
- **Xwayland starts on demand — observed and source.** No `Xwayland` process existed after login on either GNOME guest, while Mutter listened on `/tmp/.X11-unix/X0`, `X1` and their abstract twins. The first X11 connection started `Xwayland :0 -rootless -noreset -accessx -core -auth <the XAUTHORITY file> -listenfd … -displayfd 6 -initfd 7 -byteswappedclients -enable-ei-portal`. That first connection's setup took 0.066 s (Ubuntu) and 0.070 s (Fedora) mid-session and 0.588 s (Fedora) and 0.705 s (Ubuntu) from the autostarted unit; later ones took under 1 ms. Mutter chooses on-demand when it runs inside a systemd user unit and mandatory otherwise (`sd_pid_get_user_unit`, [`src/core/meta-context-main.c`](https://github.com/GNOME/mutter/blob/51.1/src/core/meta-context-main.c)). `org.gnome.mutter experimental-features` was empty on Ubuntu, so the `autoclose-xwayland` feature that stops Xwayland 10 s after its last client was off; Fedora's Mutter has no such key.
- **Authentication — observed:** the authority file held two entries, family 256 (local) and 65535 (wild), both with the hostname as address, an empty display number, the name `MIT-MAGIC-COOKIE-1` and 16 bytes of data. Sending that name and data in the connection setup was accepted. **Documented:** the setup's authorization fields ([X11 protocol, connection setup](https://xorg.freedesktop.org/archive/current/doc/xproto/x11protocol.html)), the cookie scheme ([Xsecurity(7)](https://xorg.freedesktop.org/archive/current/doc/man/man7/Xsecurity.7.xhtml)) and `XAUTHORITY` as the file's location ([Xau(3)](https://xorg.freedesktop.org/archive/current/doc/man/man3/Xau.3.xhtml)). No primary source for the file's byte layout was found; the layout parsed here is a big-endian 16-bit family, then address, number, name and data, each a big-endian 16-bit length and its bytes.
- **Plasma, observed:** KWin had started `Xwayland :0 -auth /run/user/1000/xauth_… -listenfd … -wm …` 0.9 s after exporting `DISPLAY`, before any client of this run connected.

### A2. A windowless X11 client learning of and reading a Wayland-native copy

**Observed on both GNOME guests**, from a user unit, with the client's only window an unmapped 1×1 `InputOnly` child of the root. The only other X11 clients were `mutter-x11-frames`, `ibus-x11` and Mutter itself, none with a mapped application window.

| `wl-copy` offered | X11 targets seen | Read as | Result |
|---|---|---|---|
| text | `UTF8_STRING`, `STRING`, `TEXT`, `text/plain;charset=utf-8`, `text/plain` (twice), `TARGETS`, `TIMESTAMP` | `UTF8_STRING` | same SHA-256 |
| `text/html` | the text targets and `text/html` | `text/html` | same SHA-256 |
| `image/png`, 7.8 KB | `image/png`, `TARGETS`, `TIMESTAMP` | `image/png` | same SHA-256 |
| `text/uri-list` | the text targets and `text/uri-list` | `text/uri-list` | same SHA-256 |
| `x-special/gnome-copied-files` | that target, `TARGETS`, `TIMESTAMP` | the same | same SHA-256 |
| `application/octet-stream`, 48 MiB | that target, `TARGETS`, `TIMESTAMP` | the same, by INCR in 4 chunks | same SHA-256, in 0.235 s (Ubuntu) and 0.194 s (Fedora) |

- **Latency.** The XFixes `SelectionNotify` arrived 57 and 58 ms (Ubuntu) and 64, 68 and 65 ms (Fedora) after `wl-copy` was launched, which includes that process's own start. `TARGETS` then took 1–6 ms and each small read 1–13 ms.
- **Right after login.** The autostarted unit's connection found CLIPBOARD unowned on both guests. Its first notification was for the first `wl-copy` after login, which on Ubuntu was made 3.3 s after the unit started and was notified 38 ms after `wl-copy` was launched.
- **Locked.** With the screen locked the client still connected and read: the content was the empty text of the next finding. `wl-copy` and `wl-paste` each hung until killed while locked.
- **The lock empties the clipboard.** On Fedora, `wl-copy` held 26 bytes of text for 6 s; 4 s after `loginctl lock-session` the `wl-copy` process was gone, the targets were `text/plain;charset=utf-8`, `UTF8_STRING`, `TARGETS`, `TIMESTAMP`, and the read returned 0 bytes, during the lock and after `loginctl unlock-session`. On Ubuntu a windowless X11 owner received `SelectionClear` 60 ms after its last request before the lock, and `text/html` was no longer offered after the unlock. **Source:** `lock()` in GNOME Shell 51.1's [`js/ui/screenShield.js`](https://github.com/GNOME/gnome-shell/blob/51.1/js/ui/screenShield.js) sets CLIPBOARD and PRIMARY to an empty string, under the comment "Clear the clipboard - otherwise, its contents may be leaked to unauthorized parties by pasting into the unlock dialog's password entry and unmasking the entry".
- **A Wayland client without focus cannot do this.** **Documented:** the selection event "is sent to a client immediately before receiving keyboard focus and when a new selection is set while the client has keyboard focus" ([`wl_data_device.selection`](https://wayland.app/protocols/wayland#wl_data_device:event:selection)). **Source:** Mutter cancels a `set_selection` from any client but the focused one ([`src/wayland/meta-wayland-data-device.c`](https://github.com/GNOME/mutter/blob/51.1/src/wayland/meta-wayland-data-device.c)). **Observed:** on Fedora, whose session logs in to the Activities overview, `wl-copy` hung while `org.gnome.Shell` `OverviewActive` was true and returned in 65 ms once it was false.

### A3. A windowless X11 client owning CLIPBOARD

**Observed on both GNOME guests.** After `SetSelectionOwner` with a timestamp from a `PropertyNotify`, `GetSelectionOwner` returned the client's window, and `wl-paste -l` listed its targets.

| Offered by the X11 client | `wl-paste -n -t …` | Ubuntu (Mutter 50.1) | Fedora (Mutter 51.1) |
|---|---|---|---|
| `UTF8_STRING`, `text/plain;charset=utf-8`, `text/plain`, `text/html` | the UTF-8 text; `text/html` | same SHA-256, 52 and 33 ms | same, 22 and 31 ms |
| `image/png` | `image/png` | same, 42 ms | same, 41 ms |
| `text/uri-list`, `x-special/gnome-copied-files` | each | same, 40 and 26 ms | same, 34 and 31 ms |
| 48 MiB by INCR, 262,076-byte chunks | `application/octet-stream` | same, 0.17–0.22 s | **262,076 bytes, then no end-of-file** |
| 48 MiB by INCR, 4 MiB chunks after `BigReqEnable` | the same | same, 0.17–0.23 s | same, 0.09–0.17 s |

- **The INCR fault on Mutter 51.1.** With a 4 MiB payload and the chunk size varied:

  | Chunk, bytes | Fedora (Mutter 51.1) | Ubuntu (Mutter 50.1) |
  |---|---|---|
  | 4,096 · 65,536 · 262,076 · 262,144 | `wl-paste` got exactly one chunk and never end-of-file (killed after 10 s), with and without BIG-REQUESTS enabled | complete |
  | 300,000 · 524,288 | complete, 3 of 3 runs each | — |
  | 786,432 | complete once; all 4,194,304 bytes but no end-of-file, twice | — |
  | 1,048,576 · 2,097,152 · 4,194,300 | complete | complete |
  | `xsel` 1.2.1 as owner (4,000 bytes read before the kill) | one piece, never end-of-file | complete |
  | `xclip` 0.13 as owner | complete | complete |

  In every failing run the owner saw Mutter delete the property after each chunk through to the zero-length one, in 61–78 ms. `xclip` reading the same 262,076-byte-chunk owner over X11 got the whole payload. Mutter's three X11 selection files are identical between the 50.1 and 51.1 tags but for error-handling and timer-helper lines. The cause is not traced.
- **Mutter reads a new owner's content at once.** At each ownership Mutter requested `TARGETS` and then, with no paste, `UTF8_STRING` when text was offered, or `image/png` when an image and no text was. It requested nothing for `text/uri-list`, `x-special/gnome-copied-files` or `application/octet-stream` until `wl-paste` asked. **Source:** `owner_changed_cb` in [`src/core/meta-clipboard-manager.c`](https://github.com/GNOME/mutter/blob/51.1/src/core/meta-clipboard-manager.c) copies the most preferred of `text/plain;charset=utf-8`, `text/plain` and seven image types from every new owner, up to 4 MiB of text or 200 MiB of image, and takes ownership with that copy when the owner goes.
- **When the owner exits.** After the text-and-HTML owner was stopped, `wl-paste -l` listed only `text/plain;charset=utf-8`, with the same text; `text/html` was gone. After the PNG owner was stopped, `image/png` was still served with the same bytes.
- **Focus and time (Ubuntu).** The owner kept the selection, and served `text/html` with the same bytes, through GNOME Text Editor opening and closing, the overview opening and closing, and 6 minutes, ending only at the lock above. A second owner, started after the unlock, served `text/html` and `image/png` with the same bytes 31 minutes later, having served three pastes in between. An owner that took the selection while the screen was locked (Fedora) still held it 64 s later, after the unlock, when `wl-paste` read its text.
- **Other X11 clients' requests.** `mutter-x11-frames` requested `TARGETS` at every ownership and nothing else.

### A4. What documents the bridge

- **No specification or documentation was found** for the selection bridge between Xwayland and Wayland clients: not in the Wayland protocol, the Xwayland documentation, or GNOME's or Mutter's.
- **Source:** Mutter selects XFixes selection input for CLIPBOARD, PRIMARY and `XdndSelection`, turns a new X11 owner into the session's selection owner, and for any other owner takes the X11 selection itself under the comment "If the owner is non-X11, claim the selection on our selection window, so X11 apps can interface with it" ([`src/x11/meta-x11-selection.c`](https://github.com/GNOME/mutter/blob/51.1/src/x11/meta-x11-selection.c)). That file holds no test of focus.
- **Other compositors refuse the read on purpose.**
  - KWin: "If the selection is owned by a Wayland client, X11 clients can access it only when they are focused" ([`src/xwayland/clipboard.cpp`](https://github.com/KDE/kwin/blob/v6.8.4/src/xwayland/clipboard.cpp)); a KWin maintainer on the report that asked for Mutter's behavior: "It's definitely intentional", and another: "mutter doesn't check whether the client is focused unlike kwin or sway" ([KDE bug 470175](https://bugs.kde.org/show_bug.cgi?id=470175), resolved intentional). **Observed on Plasma 6.8.4:** the windowless X11 client found CLIPBOARD unowned while `wl-copy` held text, and its `TARGETS` request was refused; the same client owning CLIPBOARD was read by `wl-paste`.
  - wlroots: "No xwayland surface focused, deny access to clipboard" ([`xwayland/selection/outgoing.c`](https://github.com/swaywm/wlroots/blob/master/xwayland/selection/outgoing.c), the archived GitHub mirror; the current tree on gitlab.freedesktop.org refused the fetch).
- **GNOME's position on third-party clipboard access.** Mutter issues [#524](https://gitlab.gnome.org/GNOME/mutter/-/issues/524) (wlr-data-control, opened and closed 2019-03-22), [#3941](https://gitlab.gnome.org/GNOME/mutter/-/issues/3941) (ext-data-control, opened and closed 2025-02-28), [#4333](https://gitlab.gnome.org/GNOME/mutter/-/issues/4333) (closed 2025-09-20) and [#1602](https://gitlab.gnome.org/GNOME/mutter/-/issues/1602) ("Third-party clipboard managers support on wayland", closed 2026-04-16) are all closed; #1602's own text calls running a manager under Xwayland "abusing mutter's ability to sync the wayland and the XWayland clipboards". Their titles, states and dates were read through GitLab's REST API. The maintainers' comments, and with them the stated reason for each closure, could not be read: the API's notes need authentication and the pages refused the fetch.
- **No statement was found** by a Mutter or GNOME Shell developer that an unfocused X11 client reading the clipboard is supported, tolerated, or to be closed.
- **Observed: Mutter advertises no data-control global.** The globals a user unit received on Mutter 50.1 and 51.1 held `wl_data_device_manager` and `zwp_primary_selection_device_manager_v1` and neither `ext_data_control_manager_v1` nor `zwlr_data_control_manager_v1`. [wayland.app](https://wayland.app/protocols/ext-data-control-v1) lists Mutter 51 as supporting neither.
- **Others' agents.**
  - spice-vdagent 0.23.0 forces GTK3 onto X11, under "need to use X11 as talking to Wayland will cause bugs" ([`src/vdagent/vdagent.c`](https://sources.debian.org/src/spice-vdagent/0.23.0-4/src/vdagent/vdagent.c/)).
  - VirtualBox's Wayland clipboard helpers prefer ext-data-control, then wlr-data-control, then a GTK window shown to take focus ([`VBoxClient/wayland.cpp`](https://github.com/VirtualBox/virtualbox/blob/main/src/VBox/Additions/x11/VBoxClient/wayland.cpp)).
  - A KWin maintainer on spice-vdagent failing there: "It's up to spice-vdagent to fix its Wayland support, we will not add very bad workarounds for this" ([KDE bug 510225](https://bugs.kde.org/show_bug.cgi?id=510225)).
- **Xwayland's future in GNOME — documented:** the removal of the X11 session "does not affect XWayland, it's only about the X11/Xorg session and related functionality" ([GNOME release team, 2025-06-08](https://blogs.gnome.org/alatiera/2025/06/08/the-x11-session-removal/)).

### A5. The other GNOME routes

- **XDG Desktop Portal `Clipboard` — documented, and a dialog.**
  - The interface "does not create its own sessions"; it works inside a RemoteDesktop or InputCapture session, `RequestClipboard` "must be made before the session starts", and for input capture "clipboard access is only available while the session is active" ([Clipboard](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Clipboard.html)).
  - RemoteDesktop's `Start` "will typically result in the portal presenting a dialog letting the user select what to share"; version 2 adds `persist_mode` and a `restore_token` that "is invalidated after using it once" ([RemoteDesktop](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.RemoteDesktop.html)).
  - Portals "are designed to be usable by all apps, including ones which are confined by sandboxes" ([portal documentation](https://flatpak.github.io/xdg-desktop-portal/docs/)).
  - **Observed on Ubuntu 26.04.1** (RemoteDesktop version 2, Clipboard version 1), from a user unit: `CreateSession`, `SelectDevices` (keyboard, `persist_mode` 2) and `RequestClipboard` each succeeded at once; `Start` had no response in 15 s, and the session's journal gained the line `Failed to associate portal window with parent window`. The request was then closed. The guest's screen was not looked at.
  - **Source:** GNOME's backend skips the dialog only when restore data is accepted, and saves restore data only for a session with a stream or a device ([`src/remotedesktop.c`](https://github.com/GNOME/xdg-desktop-portal-gnome/blob/main/src/remotedesktop.c)).
  - `SelectionRead` and `SelectionWrite` pass file descriptors; the agent's D-Bus client refuses a message that carries one (`DBusProtocolError.unixFDsNotNegotiated`).
- **`org.gnome.Mutter.RemoteDesktop` — works unprompted, and is private.**
  - **Observed on Fedora (Mutter 51.1)**, from a user unit: `CreateSession` and `EnableClipboard` succeeded with no `Start`. `SelectionOwnerChanged` arrived for a `wl-copy`, and `SelectionRead` returned its 33 bytes. After `SetSelection`, `SelectionTransfer` arrived, `SelectionWrite` and `SelectionWriteDone` answered it, and `wl-paste` printed the text. On Ubuntu (Mutter 50.1) the same two calls succeeded and `SelectionRead` returned the 32 bytes a windowless X11 client was offering.
  - **Documented:** "This API is private and not intended to be used outside of the integrated system that uses libmutter. No compatibility between versions are promised" ([`org.gnome.Mutter.RemoteDesktop.xml`](https://github.com/GNOME/mutter/blob/51.1/data/dbus-interfaces/org.gnome.Mutter.RemoteDesktop.xml)).
  - **Source:** a session's methods check only that the caller is the peer that created it ([`src/backends/meta-remote-desktop-session.c`](https://github.com/GNOME/mutter/blob/51.1/src/backends/meta-remote-desktop-session.c)). gnome-remote-desktop is its user ([`src/grd-session.c`](https://github.com/GNOME/gnome-remote-desktop/blob/master/src/grd-session.c)).
- **A GNOME Shell extension — documented API, coupled to each Shell release.**
  - `Meta.Selection` has `owner-changed`, `get_mimetypes`, `transfer_async` and `set_owner` ([Meta.Selection](https://mutter.gnome.org/meta/class.Selection.html)).
  - Extensions "that access the clipboard, with or without user interaction, MUST declare it in the description", "MUST NOT share clipboard data with a third-party without explicit user interaction" and "MUST NOT include binary executables or libraries" ([review guidelines](https://gjs.guide/extensions/review-guidelines/review-guidelines.html)).
  - An extension lists the Shell versions it supports and, in the `user` session mode alone, is "enabled when the session is unlocked and disabled when it locks" ([anatomy](https://gjs.guide/extensions/overview/anatomy.html)).
  - Not exercised here.
- **Accessibility — no.** AT-SPI's `EditableText` has `copy_text`, `cut_text` and `paste_text` and nothing that returns the clipboard's content ([EditableText](https://gnome.pages.gitlab.gnome.org/at-spi2-core/libatspi/iface.EditableText.html)).
- **Input method — nothing found.** No IBus interface carrying clipboard content was found.
- **Mutter merge request !5388**, "wayland: Add explicit paste destinations for history UIs", is linked from #1602; its state was not read.

## B. `ext-data-control-v1`

- **Documented.** "This protocol allows a privileged client to control data devices. In particular, the client will be able to manage the current selection and take the role of a clipboard manager" ([protocol](https://wayland.app/protocols/ext-data-control-v1)). The offer's `receive` and the source's `send` each carry one MIME type and one file descriptor; the text sets no size limit. It has selection and primary-selection requests and events and none for drag and drop.
- **Who implements it** ([wayland.app's compositor table](https://wayland.app/protocols/ext-data-control-v1), read 2026-12-06): KWin 6.7, Sway 1.11, Hyprland 0.57.2, niri 26.04, COSMIC 1.11.0, labwc 0.20.2, river 0.5.0 and Mir 2.26 do; Mutter 51, Wayfire 0.9.0 and Weston 15.0.1 do not. The older `wlr-data-control-unstable-v1` is in Sway, Hyprland, niri, COSMIC, labwc, river and Wayfire.
  - **KWin — source:** `src/wayland/CMakeLists.txt` lists only the wlr protocol at tag v6.3.0, both at v6.4.0 and only the ext protocol from v6.5.0. **Documented:** "We support ext_data_control_manager_v1 which is the newer standardised version of the wlroots data-control protocol" ([KDE bug 513822](https://bugs.kde.org/show_bug.cgi?id=513822)).
  - **Sway — documented:** 1.11 adds "support for ext-data-control-v1 as an alternative protocol for clipboard managers" and "depends on wlroots 0.19.0" ([release notes](https://github.com/swaywm/sway/releases/tag/1.11)).
- **Who may bind it.**
  - **Source, KWin 6.8.4:** `ext_data_control_manager_v1` is in `restrictedInterfaces`, which are withheld from a client that `isSandboxed()` and from no other ([`src/wayland_server.cpp`](https://github.com/KDE/kwin/blob/v6.8.4/src/wayland_server.cpp)).
  - **Source, Sway 1.11:** both data-control globals are in `is_privileged`, shown only to a client with no security context ([`sway/server.c`](https://github.com/swaywm/sway/blob/1.11/sway/server.c)).
  - The policy of Hyprland, niri, COSMIC, labwc and river was not read.
- **Observed on Plasma 6.8.4**, from the autostarted user unit, with a client that creates no surface:

  | | Result |
  |---|---|
  | Globals | `ext_data_control_manager_v1` version 1, beside `wp_security_context_manager_v1`; no `zwlr_data_control_manager_v1` |
  | At login | `selection` with no offer |
  | `wl-copy` text, three times | `selection` 20, 27 and 19 ms after `wl-copy` was launched; the 8 bytes read in 1 ms |
  | HTML, PNG, `text/uri-list`, 48 MiB | every kind read with the same SHA-256; 48 MiB in 0.028 s |
  | Owning text and HTML, PNG, `text/uri-list`, 48 MiB | `wl-paste` read each with the same SHA-256; 48 MiB in 0.051 s |
  | Unasked reads at ownership (the watcher stopped) | `text/plain;charset=utf-8` and `text/uri-list` once each; nothing for `image/png` (7.8 KB or 48 MiB), `text/html` or `application/octet-stream` |
  | Screen locked (`org.freedesktop.ScreenSaver` `GetActive` true) | `wl-paste` read the owner's `text/html`; a `wl-copy` made while locked took the selection (`cancelled` to the owner) and was read after the unlock |

  On Plasma `wl-copy` and `wl-paste` are themselves data-control clients, so these rows show two such clients exchanging through KWin.
- **Sway was not run.** A live check needs a guest with Sway 1.11 or later logged in on the VM's display, the unit and client of *Method*, and `wl-copy` and `wl-paste`.

## C. A drag leaving the guest's display

- **Wayland — documented.** A drag's `enter` "is sent when an active drag-and-drop pointer enters a surface owned by the client", and `start_drag` needs "an active implicit grab" ([`wl_data_device`](https://wayland.app/protocols/wayland#wl_data_device)). No core event tells another client that a drag exists. `ext-data-control-v1` has no drag interface. [`xdg-toplevel-drag-v1`](https://wayland.app/protocols/xdg-toplevel-drag-v1) "enhances normal drag and drop with the ability to move a window at the same time" and adds no observer. The portal's [InputCapture](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.InputCapture.html) capabilities are keyboard, pointer and touchscreen; no portal for drag and drop is listed. [FileTransfer](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.FileTransfer.html) carries a drag's files between its two ends.
- **X11 — documented.** "When a drag begins, the source takes ownership of `XdndSelection`", and `XdndEnter` goes to the window under the pointer that has `XdndAware` ([XDND version 5](https://www.freedesktop.org/wiki/Specifications/XDND/)). The specification defines the source, the target and a proxy for the target, and no third party.
- **Source, Mutter 51.1.** Mutter sends `XdndEnter` to the X11 window that has the drag's focus ([`src/wayland/meta-xwayland-dnd.c`](https://github.com/GNOME/mutter/blob/51.1/src/wayland/meta-xwayland-dnd.c)), and takes `XdndSelection` for a non-X11 owner as it does CLIPBOARD (A4).
- **Other agents.** open-vm-tools detects a guest drag with an X11 window it shows under the pointer ([`dndUIX11.cpp`](https://github.com/vmware/open-vm-tools/blob/master/open-vm-tools/services/plugins/dndcp/dndUIX11.cpp)); VirtualBox's Wayland helper has `@todo implement DnD`; spice-vdagent's README lists file transfer "from the client to the agent" only.
- **Conclusion from the evidence:** no documented route, on Wayland or X11, tells a process with no surface under the pointer that a drag is in progress or is leaving the display. No drag was performed in this spike.

## D. The protocol surface, without libX11, libxcb or libwayland

Both probe clients are Python scripts using only `socket`, `struct`, `select`, `os` and `hashlib`; every A2, A3 and B observation above was made through them.

**X11** (416 lines with its command line):

- Connection: the Xauthority file's entries, the setup request with the authorization name and data, and the setup reply's resource-id base and mask, maximum request length and first root window.
- 13 core requests: `CreateWindow`, `ChangeWindowAttributes`, `InternAtom`, `GetAtomName`, `ChangeProperty`, `DeleteProperty`, `GetProperty`, `SetSelectionOwner`, `GetSelectionOwner`, `ConvertSelection`, `SendEvent`, `QueryExtension`, `GetInputFocus` (as a round trip).
- 3 extension requests: XFixes `QueryVersion` and `SelectSelectionInput`; BIG-REQUESTS `Enable`.
- 8 reply layouts, the error packet, and 5 events: `PropertyNotify`, `SelectionClear`, `SelectionRequest`, `SelectionNotify`, XFixes `SelectionNotify`.
- Conventions: a timestamp from a zero-length property append; `TARGETS` and `TIMESTAMP`; INCR in both directions.
- Not built: `MULTIPLE`, which [ICCCM §2.6.2](https://xorg.freedesktop.org/archive/current/doc/xorg-docs/icccm/icccm.html) requires of an owner and which nothing requested here; PRIMARY; `SAVE_TARGETS`.
- Sizes: the server reported a maximum request of 262,140 bytes, and 16,777,212 after `BigReqEnable` ([BIG-REQUESTS](https://xorg.freedesktop.org/archive/current/doc/bigreqsproto/bigreq.html)). Mutter's own INCR replies came in 4 chunks for 48 MiB.

**Wayland, `ext-data-control-v1`** (182 lines):

- 10 requests: `wl_display.get_registry` and `sync`; `wl_registry.bind`; the manager's `create_data_source` and `get_data_device`; the device's `set_selection`; the source's `offer`; the offer's `receive`; and the two `destroy` requests a long-lived client needs, which the probe did not send.
- 9 events: `wl_display.error`; `wl_registry.global`; `wl_callback.done`; the device's `data_offer`, `selection` and `finished`; the offer's `offer`; the source's `send` and `cancelled`. `primary_selection` arrives too and was ignored.
- `SCM_RIGHTS`: one descriptor sent with `receive`, one received with `send`; the payload moves through a pipe.

## Ruled out

- **A Wayland client with no surface on Mutter:** the core protocol gives the selection only to the focused client, and Mutter advertises no data-control protocol (A2, A4).
- **`wlr-data-control-unstable-v1` on Plasma 6.5 or later:** removed (B).
- **The X11 bridge on Plasma and wlroots compositors:** read access is refused with no X11 window focused (A4).
- **Accessibility:** no interface returns clipboard content (A5).

## Unknown

- Whether an application's own Copy and Paste behave as `wl-copy` and `wl-paste` did. `wl-copy` on GNOME takes focus with a surface of its own and serves from a forked process; an application offers its own targets (GTK4 adds `application/vnd.portal.filetransfer` for files) and may ask an X11 owner for `MULTIPLE` or for targets by other names. GTK, Qt and a browser as paste destinations were not run, nor Files copying or pasting a file.
- Whether the Mutter 51.1 INCR fault also truncates a paste into an application, its cause, and whether a Mutter report exists.
- Why Mutter's maintainers closed #524, #3941, #1602 and #4333, in their words.
- What the RemoteDesktop portal's dialog says on GNOME 50 and 51, whether a session with clipboard access and one device restores without the dialog at the next login, whether GNOME shows its remote-session indicator for it, and whether the session survives the lock.
- Whether `org.gnome.Mutter.RemoteDesktop` with clipboard alone shows an indicator, and whether it answers during the lock.
- Whether a windowless X11 client sees `XdndSelection` change owner when a Wayland-native drag starts under Mutter, and can read it.
- Any data-control compositor other than KWin 6.8.4, live; the bind policy of Hyprland, niri, COSMIC, labwc and river.
- GNOME on Ubuntu 24.04 and Fedora 44.

## Method

Each clone was made with `kernova clone --new-machine`, started, and reached with `ssh pbear@<address>`. Unit-shaped checks ran as `systemd-run --user --wait --pipe -p PartOf=graphical-session.target -p After=graphical-session.target …`, or the same with `--unit <name>` and no `--wait` for a client that stays, its output read from `journalctl --user -u <name>`. `wl-copy` and `wl-paste` ran from the SSH shell with `WAYLAND_DISPLAY` set by hand. Payloads were compared by SHA-256; times are each client's own clock readings.

1. **Versions:** `/etc/os-release`, `uname -r`, `gnome-shell --version`, `rpm -q` or `dpkg-query -W`.
2. **Environment (A1):** `env` and `/proc/self/cgroup` in a transient unit; `pgrep -a Xwayland`, `ss -xl` and `ls /tmp/.X11-unix` before and after the first X11 connection. For login, three files in the guest, then a reboot:
   - `~/.config/systemd/user/clipspike.service` with the agent's `[Unit]` lines (`PartOf=`, `After=`, `StartLimitIntervalSec=0`) and `Type=exec`, `Restart=on-failure`, `RestartSec=5s`, running a script that prints the time, `/proc/uptime`, the five variables and `systemctl --user is-active graphical-session.target`, connects once, and then watches;
   - `~/.config/autostart/clipspike.desktop` with `Exec=systemctl --user start clipspike.service`;
   - an enabled `envpoll.service` (`WantedBy=default.target`) printing the manager's environment, the X11 sockets and `pgrep -c Xwayland` whenever they change, every 100 ms.
3. **The X11 client.** It opens `/tmp/.X11-unix/X<n>` from `DISPLAY`, authenticates from `XAUTHORITY`, and creates one unmapped `InputOnly` window with `PropertyChangeMask`.
   - *Watch:* XFixes `SelectSelectionInput` on CLIPBOARD with all three masks; on each event, `ConvertSelection` to `TARGETS` and then to each named target with the event's timestamp, reading the property whole or, when its type is `INCR`, chunk by chunk on `PropertyNotify`.
   - *Own:* `SetSelectionOwner`, then answering `SelectionRequest` for `TARGETS`, `TIMESTAMP` and each MIME type from a file, switching to INCR above the chunk size and sending each next chunk on the requestor's property deletion.
4. **A2:** the watcher in a unit; then `printf … | wl-copy`, `wl-copy -t text/html`, `wl-copy -t image/png < img.png` (a 64×64 PNG), `wl-copy -t text/uri-list`, `wl-copy -t x-special/gnome-copied-files` (`copy`, a newline and a `file://` URI), and `wl-copy -t application/octet-stream < big.bin` (50,331,648 bytes of `/dev/urandom`), one second apart.
5. **A3:** the owner in a unit with `MIME=file` pairs, then `wl-paste -l` and `timeout 20 wl-paste -n -t <type> | sha256sum`. The chunk sweep used 1, 4, 16 and 48 MiB prefixes of `big.bin`. `xclip -quiet -selection clipboard -t application/octet-stream -i` and `xsel -b -i --nodetach` (on base64 text) served as owners from the same kind of unit, and `xclip -selection clipboard -o` as an X11 reader.
6. **Focus and overview:** `systemd-run --user gnome-text-editor --new-window`, stopped after 4 s; `busctl --user set-property org.gnome.Shell /org/gnome/Shell org.gnome.Shell OverviewActive b true` and `false`.
7. **Lock:** `gsettings set org.gnome.desktop.session idle-delay 0` first; `loginctl lock-session <seat0's session>` and `unlock-session`; state from `gdbus call --session --dest org.gnome.ScreenSaver --object-path /org/gnome/ScreenSaver --method org.gnome.ScreenSaver.GetActive`, and on Plasma from `org.freedesktop.ScreenSaver` at `/ScreenSaver`.
8. **Mutter's D-Bus interface (A5):** a PyGObject script in a unit: `CreateSession`, `EnableClipboard`, then either reading `text/plain;charset=utf-8` with `SelectionRead` on `SelectionOwnerChanged`, or `SetSelection` and answering `SelectionTransfer`.
9. **The portal (A5):** a PyGObject script in a unit: `CreateSession`, `SelectDevices` with `types` 1 and `persist_mode` 2, `Clipboard.RequestClipboard`, `Start` with an empty parent window, 15 s for the `Response`, then `Request.Close`.
10. **Plasma (B):** `sudo dnf install plasma-workspace plasma-desktop kwin konsole`, `Session=plasma` in `/var/lib/AccountsService/users/pbear`, reboot. The Wayland client binds `wl_seat` and `ext_data_control_manager_v1`, calls `get_data_device`, and either reads each `selection`'s offer through a pipe or creates a source, offers MIME types, calls `set_selection` and writes the file to each `send` descriptor. Steps 4, 5 and 7 were repeated with it, and step 3's X11 client was run once for A4.
11. **Globals (A4):** the Wayland client's registry listing, from a unit, on each session.
12. **Sources** were read from each project's GitHub mirror at the tag named in its link: Mutter and GNOME Shell 51.1, KWin v6.3.0 to v6.8.4, Sway 1.11; and from the default branch on 2026-12-06 where the link names `main` or `master`.
