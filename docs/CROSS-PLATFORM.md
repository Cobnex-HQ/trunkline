# Trunkline on Android, Windows, Linux and Apple devices

## Pick a connection

| Goal | How to connect | What to expect |
| --- | --- | --- |
| Check a screen or exchange files | Use a Trunkline pairing link and passcode | Pinned TLS, lightweight JPEG preview, optional left clicks, host-approved files |
| Stream a Mac to Android | Enable Android streaming in Desktop sharing | H.264 or optional HEVC, optional Opus or PCM stereo, input over pinned TLS and [optional encrypted UDP media](STREAMING-PERFORMANCE.md) |
| Stream a Windows or Linux desktop with sound and input | Pair with Sunshine, then choose Desktop | A separate native streaming connection. Actual frame rate depends on the host, client and network |
| Connect from outside home | Use a private VPN that routes between the two devices | No public port forwarding. The VPN must already be connected |
| Use the original Mac workspace | Connect from the Swift app on iPhone, iPad or Mac | Existing Mac streaming, virtual display and Away paths still apply |

Windows, Linux and Mac can host. Android, iPhone and iPad are viewers. Android requires API 28 or newer. On Linux use an X11 session for capture. The portable preview requests one image at a time, up to 1440 pixels on its longest side. Use the streaming option for interactive work.

## Start sharing

1. On Windows or Linux, open **Share**. Choose the LAN or VPN address and the display. Leave clicks off for view-only sharing. Click **Select exchange folder** only if you want read and upload access. Choose an empty dedicated folder outside startup folders and synced locations.
2. Click **Start sharing**. Send the link and passcode privately. Each start creates a new certificate and passcode. The viewer must use the new link. Approve the incoming request promptly on the host. Five wrong passcodes stop the listener. This mode requires someone on the host to approve connections.
3. On a Mac host, use **My Mac → Sharing**. In **Desktop sharing**, enable the primary screen preview for Android, Windows and Linux. Grant Screen Recording permission. Left clicks need separate consent and Accessibility permission. The Mac's device and folder policies apply.
4. On the viewer, enter the pairing link and passcode and choose **Connect**. Use **Options → Shared files** on Apple devices, **Files** on Android or **Shared files** on desktop. Uploads go to the shared root. Kotlin hosts expose regular files at the top level only. Files up to 512 MiB use 128 KiB chunks. Existing files on the host cannot be overwritten. Android stages the full download in app-private storage before copying it to the chosen document. Allow enough free space for both copies. An interrupted network transfer may leave an empty document. If the final local copy fails, discard any partial document.
5. Stop sharing on the host when finished. Notifications and any windows on the selected screen can be visible. Trunkline's click switch and stop button govern only the Trunkline preview.

## Android phones and tablets

1. Use the updated Mac host and Android app together. On the Mac open **My Mac → Sharing → Desktop sharing**. Enable sharing the primary screen, then **Allow native Android streaming**. Screen Recording permission is required. Turn on **Share system audio** and **Allow keyboard and pointer control** separately if desired. Input requires Accessibility access. Reconnect after changing permissions.
2. Paste the pairing link and passcode. On Android 17 grant local network access when requested. Each successful connection saves the computer. Opt in to **Save passcode on this device** for one-tap access. Use the computer menu to forget a saved entry. Leave this off on shared devices.
3. Choose **Desktop**. Swipe the floating tools horizontally for **Full screen**, **Keyboard**, **Trackpad**, **Sound on**, **Quality** and frame refresh. In full screen tap the top-right menu to reveal controls. Hold for a right click and scroll with two fingers. The quality setting is a target. Network latency, encoder and decoder limits affect delivered FPS. PCM audio adds about 1.54 Mbit/s.
4. On a wide Android device choose **Extend display** to request a separate, size-matched Mac desktop. The existing Mac virtual display feature must be available and free of other active desktop streams. **Main display** switches the Android stream back. If the Mac cannot create a display, Trunkline shows its error.
5. Use **Terminal** to open, rename and end Mac shell sessions. The Android console is line-oriented and supports commands and common control keys. Use **Controls** for apps, volume and Mac actions. These features require a trusted Mac connection. Windows and Linux hosts still offer the portable preview, optional clicks and files.
6. **Stay connected in background** starts a foreground service with a disconnect notification. Video and audio stop while hidden. After transport loss Trunkline retries up to five times with delays of 1, 2, 4, 8 and 16 seconds. Explicit authentication failures stop retries. Closing the app, process termination and device restart can end the session. Commands and interrupted transfers are never automatically replayed.

## Optional Sunshine and Moonlight streaming

Use a trusted [Sunshine host](https://github.com/LizardByte/Sunshine) with the Desktop app enabled. The host machine must have a working encoder, audio output and OS input permissions. The Share tab can open the local Sunshine settings. Complete pairing in Sunshine. This grants separate access, including remote input. Remove that pairing in Sunshine to revoke it.

- **Windows or Linux viewer** — Install [Moonlight Qt](https://github.com/moonlight-stream/moonlight-qt). Paste the pairing link, select **Pair Moonlight** and enter the displayed PIN in Sunshine. **Stream Desktop** asks Moonlight for 60 FPS and stereo. The launcher checks standard desktop installation paths and Linux Flatpak. It passes the computer address without the Trunkline passcode.
- **Android** — Use **Open Moonlight** to pair in [Moonlight Android](https://github.com/moonlight-stream/moonlight-android). Select 60 FPS and audio in Moonlight. To return directly to Desktop, enter the paired computer name in Trunkline. If your version lacks the shortcut activity, open Moonlight and select the computer there.
- **Apple viewers** — Connect to the portable host, choose **Options → Stream with Sunshine**, and open the desktop. Enter the PIN shown by Trunkline in Sunshine on the host. The Swift apps use their embedded streaming engines. When reconnecting after a host restart, a new pairing may be needed.

Streaming has its own display and audio configuration. Select the intended output in Sunshine separately. A view-only Trunkline link does not restrict an independently paired Moonlight client. Sound, hardware acceleration, input and sustained 60 FPS still require testing on the target machines.

## Outside home

Set up and test the private network on both devices before leaving. On Windows or Linux select the private VPN address when starting sharing. On Android and Kotlin desktop, **Optional VPN IPv4** can route a Mac pairing link to its private VPN IP. The override accepts RFC 1918 and 100.64.0.0/10 addresses and preserves the original certificate fingerprint and port. For Apple clients use the link generated for the host's VPN address. Moonlight and Sunshine must be able to reach each other over that same network.

The Kotlin clients do not use Apple Away tickets or create a VPN. Keep a separate way to reach an unattended computer. Do not expose the preview listener or Sunshine administration interface to the public internet.

## Virtual displays

- **Windows** — With a compatible [Virtual Display Driver](https://github.com/VirtualDrivers/Virtual-Display-Driver) already installed, stop sharing and select **Virtual monitors…**. Confirm the desired total count. The request changes the driver's saved configuration and can rearrange windows. Check Windows Display settings, extend the desktop and refresh the list before sharing. Use the driver controls to remove monitors. Trunkline does not install a driver or change Windows trust settings.
- **Linux** — Install the Debian package and the optional xserver-xephyr, xauth, x11-utils, dbus, xfwm4 and xfce4-panel packages. Run `trunkline-virtual 2266x1488` to open a nested X11 desktop. Other presets are 1280x720, 1366x768, 1920x1080 and 2560x1600. Open applications inside that session. Closing the session ends those applications. This is a separate desktop and cannot receive windows dragged from the original display.
- **Mac** — The existing local development build supports a separate tablet display. The portable JPEG preview always shows the primary Mac display.

## Build and verify

Use JDK 21 and Android SDK 37.0. Set ANDROID_HOME to the SDK directory. From Apps/Kotlin run the following command, using gradlew.bat in Windows Command Prompt.

```sh
./gradlew :shared:test :desktop:test :desktop:distZip :desktop:installDist :android:assembleDebug :android:lintDebug
```

The Android development APK is under android/build/outputs/apk/debug. Extract desktop/build/distributions/Trunkline.zip and run bin/Trunkline.bat on Windows or bin/Trunkline on Linux with a desktop Java runtime 17 or newer. To build the per-user Windows installer, install NSIS and run packaging/windows.ps1 in PowerShell. It verifies the bundled Temurin 21 runtime by SHA-256. On Debian run ./packaging/linux.sh. Both installers are written to desktop/build/distributions. Apple builds use the regenerated Xcode project.

The Kotlin tests check TLS, approval, input, VPN address handling and transfer boundaries. The X11 check runs under Xvfb. To test Swift against a temporary synthetic Kotlin host on macOS, run these commands from Apps/Kotlin after the build.

```sh
fixture=$(mktemp)
java -cp 'desktop/build/install/Trunkline/lib/*:desktop/build/classes/kotlin/test' trunkline.SmokeKt --fixture > "$fixture" &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; unlink "$fixture"' EXIT
sleep 2
TRUNKLINE_TEST_FIXTURE="$fixture" swift test --package-path ../../Packages/Core --filter PortableTests
```

Before a public release, run the Windows workflow and test the installed program, display driver, full streaming and VPN on physical devices. Test large transfers, interruption, rotation, scaled displays and revocation. Verify signing, third-party notices and deployment requirements separately.
