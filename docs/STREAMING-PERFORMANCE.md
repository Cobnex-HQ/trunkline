# Mobile streaming performance

For a Mac host, start with H.264 at 60 FPS. On iPhone and iPad use **High refresh rate** and **Prefer HEVC when supported** in desktop settings. On Android use **High refresh rate** or **Prefer HEVC** in desktop tools when available. These request capabilities. Actual presentation depends on display refresh, host capture, decoder, power limits and network capacity. Check **Stream statistics** on Android for the active codec and recent rendered FPS.

## What changes

- iOS bounds work in each display callback and avoids copying video payloads when converting four-byte Annex B prefixes. The display callback still runs on the main thread.
- The Mac can send Android media on a separate pinned TLS connection using a short-lived, single-use ticket from the authenticated control session. Older peers use the shared channel. Both paths use TCP, so packet loss can still delay later frames.
- Mac capture and audio use separate queues. VideoToolbox tries hardware encoding with H.264 fallback. Send backlog informs bitrate changes. Optional Opus uses 20 ms stereo packets with PCM compatibility.
- Android uses asynchronous MediaCodec callbacks, keeps at most two waiting compressed pictures and allows up to 8 ms for a brief burst. If a reference is lost it waits for a fresh keyframe. Late decoded output can be discarded independently.

## Android emulator measurements

Two runs per build on the same emulator with software graphics. A local pinned TLS fixture replayed a four-second 1280×720 H.264 test pattern at 60 FPS through adb reverse. Audio was off. The baseline used shared TLS and the candidate used separate media TLS. Measurements preceded the optional HEVC addition. These short runs do not isolate individual changes.

| Build and run | Presented FPS | p95 frame interval (ms) | Longest gap (ms) |
| --- | ---: | ---: | ---: |
| Previous 1 | 42.85 | 38.83 | 1398.59 |
| Previous 2 | 43.22 | 41.38 | 885.56 |
| Candidate 1 | 43.89 | 43.94 | 747.57 |
| Candidate 2 | 44.91 | 49.55 | 283.92 |

To repeat the measurement, find the active Trunkline SurfaceView BLAST layer with `adb shell dumpsys SurfaceFlinger --list`. Sample `dumpsys SurfaceFlinger --latency` for that layer once per second for 20 polls. Exclude initial timestamps, duplicates, zeroes and pending fences in column two. Divide the new presentation count by elapsed wall time and take differences between successive sorted timestamps. The fixture supplies periodic keyframes and does not respond to extra keyframe requests.

Mean throughput increased slightly and the longest gaps shrank, while p95 intervals worsened in both runs. This does not measure input latency. Before raising defaults, compare physical devices for ten minutes per codec on LAN and VPN, including audio, simultaneous file transfers, reconnects, thermal changes and a moving desktop. Record presented FPS, p95 intervals, stalls, audio drift and input-to-display latency.

A separate smoke check with the final debug APK reported dedicated TLS, H.264 and Opus at 1280×720. A single statistics reading showed 49 rendered FPS, 157 ms last decode and 15 queue recoveries. This was a synthetic silence packet test with emulator audio output disabled. It verifies negotiation and decoder startup only. Keep audio quality and synchronization in the physical-device test plan.
