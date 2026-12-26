# Trunkline performance and platform audit, 25 December 2026

## Which client to use

| Platform | Implemented | Evidence and limits |
| --- | --- | --- |
| iPhone and iPad | Native Mac workspace, terminal emulator, controls, files, desktop, display selection and Away access | Signed device build verified. The profile covers one device and expires 1 January 2027 at 04:43 UTC. |
| Android phone and tablet | Material 3 workspace, Mac H.264 playback, optional PCM and input, virtual display request, controls, line console with multiple shells, file exchange and VPN routing | Android 13 emulator playback and JPEG tests. The console lacks full terminal emulation. Apple Away tickets, advanced window actions and the full Apple file workflow are absent. |
| macOS | Mac host and integrated Mac desktop viewer with local and Away connections, display selection and keyboard control | Tested native encoder and renderer on Apple silicon. Live screen sharing remained opt-in and was skipped. |
| Windows x64 | Kotlin desktop viewer and attended host with preview, approved clicks and files. Full streaming launches Moonlight separately. | Built NSIS package and checked 327 extracted files including matching desktop and shared JARs and bundled Java launcher. Windows install, input, graphics, audio and firewall behavior remain untested. |
| Linux | Same Kotlin client and host. X11 capture and optional nested display. Full streaming uses Moonlight separately. | Debian package smoke tests as an unprivileged user and X11 capture on a synthetic display. Wayland, a physical GPU and Sunshine/Moonlight playback remain unverified. |

Windows and Linux lack the mobile Mac controls and terminal workspace in the Kotlin viewer. A Mac must permit the Android stream, sound and input independently. For off-site Kotlin access, arrange a private VPN route. See [connection instructions](CROSS-PLATFORM.md).

## Measurements

| Test | Baseline | Updated |
| --- | --- | --- |
| Android presented FPS, two runs | 34.58 and 31.24 | 36.89 and 41.07 |
| Android 95th percentile presentation interval | 51.4 and 59.2 ms | 47.7 and 41.6 ms |
| Android longest gap | 732 and 1131 ms | 894 and 66 ms |
| Swift debug parser, 4,096 small messages and partial header | 27.63 ms | 16.55 ms |
| Mac native 720p synthetic playback | — | 1,800 of 1,800 in 29.984 s, zero reported drops or rejections |

The same headless Android emulator used software graphics and a loopback TLS fixture replaying 720p H.264 at 60 Hz. Each run polled SurfaceFlinger 20 times, roughly once per second, and divided unique new presentation timestamps by elapsed wall time. Intermediate playback builds were measured before the final JPEG-only changes. CPU contention and emulator scheduling varied. Two runs cannot establish a device speedup or rule out long stalls. The in-app counter counts decoder releases, which can exceed presentations. Run `python3 Scripts/measure-android-playback.py SERIAL` with adb on PATH during native video to repeat the sampling method.

The Swift result is a microbenchmark. The Mac test used FFmpeg test patterns and 1,500 silent Opus packets. It cannot establish audible quality, end-to-end latency, sustained network FPS or physical device performance. Run `bash Scripts/Checks/test-mac-playback.sh` for the synthetic Mac renderer.

## Changes and regressions

- Android uses separate serial video and audio workers. The network reader can continue while the codec waits. Video queues hold at most six waiting frames and 8 MiB of payload. Overflow discards dependent frames until a keyframe. PCM queues hold up to 100 ms, dropping oldest samples on overload. The playback worker handles short audio writes. Codec draining and release run off the UI thread.
- JPEG decoding runs off both viewer UI threads. Only the newest waiting preview is retained. Views discard obsolete results. A continuous stream of terminal output no longer indefinitely defers its own redraw.
- The desktop host captures previews separately from the control loop. A test held capture open and observed the old host delay the ping until after the image. The updated host responds before capture is released. Sending remains serialized on the socket.
- The Mac skips dependent frames after congestion until a fresh keyframe arrives and rate-limits automatic recovery requests to four per second. Swift framing now compacts the incomplete tail once per batch. H.264 inspection reads Data directly.
- The previous Debian package contained root-only JARs. Running it as an ordinary user reproduced a missing Kotlin runtime error. The packaging step sets readable permissions and Linux CI checks the packaged libraries.

## Validation

- 29 Kotlin tests passed, including blocked video, blocked audio, preview replacement, queue recovery and heartbeat ordering. Android debug build, APK verification and lint passed. A deprecated activity-result API still produces a compiler warning.
- 153 Swift core tests passed, including a live loopback exchange with the Kotlin fixture. The final Android APK also displayed the Kotlin host's synthetic JPEG screen on the emulator.
- All 18 Rust transport tests passed, including the TCP-only retry case. Earlier intermittent failures under contention remain a risk. A local retry pass does not certify internet access.
- The Mac suite passed 16 tests and skipped two. The synthetic renderer ran separately and passed all five video tests. The opt-in live capture case remains untested. Some XCTest runs logged main-thread warnings. This pass did not establish physical input latency or power usage.
- Local artifacts are in `.build/Trunkline-Performance` with SHA-256 checksums. The Android APK uses a debug key, the Mac DMG contains a locally signed Apple silicon build, and the Windows executable is an unverified local installer. Version labels are unchanged. The signed iOS device build remains in `.build/tablet-ios/Build/Products/Debug-iphoneos/Trunkline.app`.
- 154 companion tests passed on an iPhone 18 Pro simulator. All three UIKit viewport tests passed on an iPad mini simulator. Neither suite establishes physical device streaming performance.
