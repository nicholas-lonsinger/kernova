# A macOS guest runs a 1280×800 display at 1x up to 132 pixels per inch, and at 2x at 144

**Date:** 2026-12-23 · **Host:** macOS 27.3.1, Debug builds of Kernova · **Guests:** macOS 27.3, 15.8.4 and 12.7.6,
clones of testing-pool VMs

## Method

The VM's display was fixed at 1280×800 pixels (`display.autoResize`, `display.sizeToWindow` and `display.hidpi` off),
and `displayPPI` was edited in the VM's `config.json` while Kernova was quit; that number is the `pixelsPerInch` of
its `VZMacGraphicsDisplayConfiguration`. Over SSH, at the guest's desktop, a probe printed the current mode of
`CGMainDisplayID()` (`CGDisplayCopyDisplayMode`: points and pixels) and `NSScreen.main`'s `backingScaleFactor`,
twice, 15 s or more apart. A second probe listed `CGDisplayCopyAllDisplayModes` with
`kCGDisplayShowDuplicateLowResolutionModes`.

## Findings

| `pixelsPerInch` | Guests | Current mode |
|---|---|---|
| 80 | 27.3, 15.8.4, 12.7.6 | 1280×800 points, 1280×800 pixels, scale 1.0 |
| 100, 110, 120, 132 | 27.3 | the same |
| 144 | 27.3, 15.8.4 | 1024×640 points, 2048×1280 pixels, scale 2.0 |

- At 144 the mode list holds 1280×800 at 1x, and the guest does not choose it.
- At 144, on 27.3, deleting `/Library/Preferences/com.apple.windowserver.displays.plist` (no windowserver
  preference existed under the user's `Library`) and restarting the guest gave the same mode, so no saved display
  preference chose it.
- With HiDPI on (2560×1600 pixels at 220), on 27.3, the guest ran 1280×800 points at scale 2.0, before and after the
  same deletion.
- Apple's [WWDC22 session 10002](https://developer.apple.com/videos/play/wwdc2022/10002/) builds its Mac display
  configuration at `pixelsPerInch: 80`.

## Not measured

A value below 80, or between 132 and 144; a display size other than 1280×800; macOS 13, 14 and 26 guests.
