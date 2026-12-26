# Device-sized desktops

Local Debug Mac builds can create a temporary, independent HiDPI desktop. Mirroring an existing display remains the default. The provider uses undocumented CoreGraphics interfaces and compiles to an unavailable stub for Release. It has no new third-party dependencies. A future macOS update could change the interfaces.

## Try it on iPad

1. Build the Mac host with `python3 Scripts/dev.py build` and run the Debug app. This requires the patched engine with the display-selection API. The older bundled fallback lacks that capability. Pair an updated iPad client.
2. In **Desktop**, close any active stream, expand the iPad window to the size you want, and choose **Display → Create iPad display**. The Mac adds an extended screen. Existing windows can be moved via **Controls** with Accessibility permission.
3. Choose **Local high** and **Open desktop** for a native-pixel stream. Lower quality profiles reduce stream resolution while preserving proportions. Tap the chevron to bring back the toolbar.
4. After rotation or window resizing, close the viewer and choose **Resize to this window** before reopening. The host checks the candidate display before releasing the previous one. Narrow windows and unsupported sizes need resizing first.
5. Select a physical display or disconnect from the Mac to remove the temporary display. Closing just the viewer keeps it for the connected session. macOS manages placement of windows from detached screens.

This requires an unlocked, logged-in Mac session for setup. It does not provide a FileVault startup screen. Verify the actual Mac, especially if headless, before relying on unattended access. The feature is hidden when unsupported.

## Verify the provider

The following smoke test temporarily connects two displays and checks their pixel and point sizes from a separate process. Run it on a Mac with a logged-in GUI session. It does not stream, capture the screen or post input.

```sh
mkdir -p .build
xcrun clang -DDEBUG=1 -fobjc-arc -framework Foundation -framework CoreGraphics Apps/macOS/Features/Desktop/TabletDisplay.m Scripts/Checks/check-tablet-display.m -o .build/check-tablet-display
.build/check-tablet-display
```

On hardware, verify pointer accuracy at all corners, text clarity with the toolbar hidden, rotation and refitting, physical display hot-plug, disconnect, and host exit. Check that the original screen retains its mode. Test both local and Away routes.

## Public API feasibility

Checked with Xcode 27.2 and the macOS 27.2 SDK. Public CoreGraphics and ScreenCaptureKit headers expose physical display modes and capture sizing. They do not expose a virtual-display creation API. This is a finding about the SDK checked, not a claim that no driver or private implementation could provide it.

[CGDisplaySetDisplayMode](https://developer.apple.com/documentation/coregraphics/cgdisplaysetdisplaymode(_:_:_:)) selects an existing monitor mode. It changes the local screen too. [SCStreamConfiguration](https://developer.apple.com/documentation/screencapturekit/scstreamconfiguration) controls capture output dimensions, scaling and cropping. Those settings do not create a differently shaped Mac workspace.

Run the read-only probe with the target device’s current usable width and height:

```sh
swift Scripts/Checks/check-desktop-sizes.swift 1488 2266
swift Scripts/Checks/check-desktop-sizes.swift 2266 1488
```

The development Mac advertised 60 modes. None matched either example ratio within 0.5%. Device models, window sizes and attached monitors differ, so rerun with the actual dimensions. The probe makes no display changes.
