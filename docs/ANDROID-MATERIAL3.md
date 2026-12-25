# Trunkline Android 0.3.0

The Android client uses Material Components for Android Views 1.14.0. The host protocol is unchanged. Use the Mac host packaged with Android 0.2 for native streaming.

## Navigation and appearance

- Below 600 dp the workspace uses a bottom navigation bar.
- From 600 dp it uses a leading navigation rail. Short windows retain one content pane.
- From 840 dp with at least 480 dp height, pairing, controls and terminal views use two panes. Video uses the available workspace.
- Use the palette icon for system colors or Trunkline's light and dark palettes. System mode uses dynamic color on supported devices. The original device illustration takes its surrounding colors from the current theme.
- Expand Private VPN to edit an address. The top app bar overflow contains Open Moonlight. The desktop toolbar overflow contains extra stream settings. Use the upload button in Files to add a document to the shared root.

## Design references

[Material Design 3](https://m3.material.io/), [navigation bars](https://m3.material.io/components/navigation-bar/overview), [navigation rails](https://m3.material.io/components/navigation-rail/overview), [text fields](https://m3.material.io/components/text-fields/overview), [Android dynamic colors](https://developer.android.com/develop/ui/views/theming/dynamic-colors).

The included APK is debug-signed. Screenshots use Android 13 emulators with a temporary local test host. No personal files, actual desktop images or real terminal history are shown. The stream pattern and frame counters are test data.
