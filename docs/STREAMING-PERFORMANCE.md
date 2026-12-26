# Mobile streaming performance

For a Mac host, start with H.264 at 60 FPS. On iPhone and iPad use **High refresh rate** and **Prefer HEVC when supported** in desktop settings. On Android use **High refresh rate** or **Prefer HEVC** in desktop tools when available. These request capabilities. Actual presentation depends on display refresh, host capture, decoder, power limits and network capacity. Check **Stream statistics** on Android for the active codec and recent rendered FPS.

## What changes

- iOS keeps the display link and layer presentation on the main thread. A serial worker prepares at most four frames per tick with a 3 ms catch-up budget and only one outstanding batch. CoreMedia returns up to six compressed buffers of at most 1 MiB each after final release. Four-byte Annex B prefixes convert in place.
- With pacing enabled, a gap triggers up to half a second of jitter protection. The client can leave one frame queued after a burst. A lone frame still advances. Absolute pointer movement shows a fading local estimate up to 8 points ahead unless Reduce Motion is on. The host gets the measured coordinates.
- SDL pulls decoded PCM from a 40 ms ring. An underrun fills the missing bytes with silence and an overflow discards the incoming packet. Adaptive quality caps bitrate at 70% under serious thermal pressure and 40% under critical pressure when a compatible host supplies live bitrate control. Recovery follows the existing healthy-sample policy.
- On the Mac portable stream, ScreenCaptureKit damage rectangles suppress empty updates except for required keyframes. Inter-frame coding carries changed blocks within a standard video stream. There is no separate tile protocol. Responsive and Save bandwidth profiles reduce each dimension to 75% after at least 600 ms of sustained large damage. A new full-resolution keyframe restores detail after 1.2 seconds without sustained motion, even on an idle desktop. Missing damage metadata preserves ordinary encoding. This resolution switch does not apply to Sunshine streams.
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

## Encrypted UDP trial

On Android, connect to an updated Mac and choose **Try encrypted UDP** in desktop tools. Check the active route in **Stream statistics**. Choose **Use TLS** to switch back. This optional transport uses UDP directly. It does not implement QUIC, forward error correction or NAT traversal. Leave TLS selected for networks with high packet loss. The separate Apple desktop streaming engine is unchanged by this option.

The authenticated control connection carries a fresh AES-256-GCM key per stream. The host sends encrypted probes only to the control peer's address. It keeps using TLS for media until the client proves receipt over the authenticated control connection. Each datagram is at most 1200 bytes including a 12-byte random nonce and 16-byte tag. A zero sequence identifies a challenge. Video uses even sequence numbers starting at two and audio uses odd numbers starting at one. The receiver retains up to two adjacent partial video frames and one partial audio packet. It delivers complete frames immediately. Once a newer video frame completes, older fragments can no longer displace it. A missing video reference triggers a keyframe request. Missing probe replies or a stopped receiver restore the TLS path. This requires a direct LAN or private VPN route that permits UDP between the two devices. No router changes are required.

Run `Scripts/Checks/test-udp-playback.sh` with the same Java and Android environment as the Kotlin build. It passes a temporary test key via a private directory and checks the Swift sender against the Kotlin receiver on loopback. The generated video is for packet assembly only. Separately, `Scripts/Checks/test-mac-playback.sh` exercises real video decoding and silent Opus playback. The 30-second Mac check processed 1800 H.264 frames with zero reported drops, zero rejections and 1500 audio packets. This measures local playback only.

## Follow-up measurements

With encrypted UDP disabled, the same local Android fixture compared two ways to present decoded output. Waiting for Choreographer on the codec thread reduced throughput, so the app retains immediate presentation with coalescing of obsolete decoded output.

| Presentation | FPS by run | p95 intervals (ms) | Longest gaps (ms) |
| --- | --- | --- | --- |
| Wait for display callback | 35.34, 29.67 | 50.60, 56.70 | 716, 997 |
| Immediate | 46.20, 42.56 | 42.70, 39.77 | 91, 854 |

The display callback ran first, followed by immediate presentation on the same emulator. This is a small sample with variable host load. It cannot establish a sustained physical device rate.

The encrypted UDP interoperability test received 60 fragmented synthetic video frames and 50 Opus packets. It confirmed that invalid challenge responses never enabled the route and that missing confirmations switched it off. The receiver tests also cover reordering, duplicate fragments, corrupted packets, size limits, audio independence and missing video references.

A separate iPhone simulator check held local discovery open for five seconds and dropped the first resume handshake. The old client timed out waiting for the third authentication. The updated client retried in 0.52–0.58 seconds across five runs. The change applies only to the first interrupted resume on a local connection with no alternative channel or Away setup pending.

For Mac playback, the optional arguments to `Scripts/Checks/test-mac-playback.sh` are frame rate (60, 90 or 120) and duration in seconds (30, 60 or 120). With no arguments it runs the original 60 FPS, 30-second check.

The 120 FPS, 30-second Mac run measured 3,600 of 3,600 submitted frames, zero dropped or rejected, and 1,500 silent Opus packets. The peak queued audio was 2,880 samples per channel (60 ms at 48 kHz), and the queue drained. These are renderer metrics, not physical display scanout or audible lip-sync measurements.

## Video packet allocation

The Android UDP receiver now retains each decrypted fragment until assembly. This avoids allocating and copying a second payload array per fragment. The decoder input path and the 8 ms queue wait are unchanged. The Mac host retains contiguous VideoToolbox memory until it has framed the packet, copies fragmented storage when necessary, and writes the wire length into the same allocation as the video.

A separate Android experiment passed a slice of the network packet to the decoder. It was removed after emulator testing. A local JVM microbenchmark compared the retained parser and the experimental parser. Each iteration cloned one H.264 packet to model the socket read, parsed it, and copied the payload into a reusable direct byte buffer. Each round processed 128 MiB. The table shows medians of three measured rounds after two warm-up rounds, using the JVM thread allocation counter and a 256 MiB heap.

| NAL size | Retained bytes allocated per frame | Experimental bytes allocated per frame | Retained time per frame | Experimental time per frame |
| --- | ---: | ---: | ---: | ---: |
| 16 KiB | 32,960 | 16,552 | 2.55 µs | 1.83 µs |
| 128 KiB | 262,336 | 131,240 | 17.29 µs | 12.64 µs |

These measurements exclude decryption, hardware decoding, display composition and network time. Both builds produced the same byte counts and sampled payload checksums. The reduced allocations did not translate to consistently higher throughput on Android.

In the 720p emulator replay, the experimental decoder path averaged 36.2 FPS versus 42.8 FPS for the previous build. With a 25-second initial warm-up and the experimental build running first and last, the results were 39.0 and 51.5 FPS versus 50.5 and 51.3 FPS for the previous build. The experimental decoder change was therefore dropped. This replay used the local TLS fixture. It does not measure the Mac host or UDP improvements.

An isolated Swift release-mode benchmark compared the H.264 framing code with the same payload and parameter sets and verified byte-for-byte equality. The benchmark alternated the order of the two implementations, processing 128 MiB per implementation per round. After one warm-up round, the median of six rounds fell from 0.99 to 0.65 µs for 16 KiB and from 7.87 to 2.68 µs for 128 KiB. This excludes screen capture and VideoToolbox encoding.

## UDP packetization and reordering

The Mac reuses a plaintext buffer within each frame while CryptoKit seals each fragment independently. An optimized Swift microbenchmark compared the old and updated framing and sealing loops with the same payload sizes. Each round processed roughly 12,000 datagrams per implementation. Run order alternated. Median times over six rounds after warm-up exclude socket writes, video encoding and display time.

| Payload | Previous time per payload | Updated time per payload |
| --- | ---: | ---: |
| 384 bytes | 1.39 µs | 1.29 µs |
| 16 KiB | 21.46 µs | 18.68 µs |
| 128 KiB | 161.23 µs | 141.91 µs |

The receiver replay used 600 synthetic H.264 packets, each split into two fragments, with a keyframe every 60 frames. Both receivers delivered all 600 in order with no recovery requests. In a second run, the last fragment of frame 30 in each zero-indexed group of 60 arrived just after the first fragment of frame 31. No packets were lost. The prior receiver delivered 300 frames and requested ten keyframes. The updated receiver delivered all 600 and requested none. This test uses a fixed keyframe schedule and counts frames passed to the decoder, not rendered FPS. It covers overlapping fragments, not arbitrary reordering or loss. An incomplete reference when the newer delta completes still triggers recovery.

## Apple video parsing

The iPhone, iPad and Mac viewers share an Annex B delimiter scanner. On ARM64 it tests 16 possible delimiter positions at a time. Short tails and other architectures use a scalar search. The Mac H.264 viewer reads contiguous input directly, joins split network entries as needed, and hands the converted buffer to CoreMedia without another full-frame copy.

On an Apple Silicon Mac, six passes over a 15,132,495-byte 1280×720 H.264 fixture took a median of 14.21 ms with the previous iOS scanner and 4.28 ms with the shared scanner. The benchmark alternated order and used six timed samples per implementation after warm-up. A separate release-mode comparison ran the old and updated iOS CoreMedia conversion functions on all 1,800 access units. All converted bytes matched. Median CPU time for the entire fixture, including input buffer creation and release, fell from 4.11 ms to 2.55 ms. These timings cover parsing and conversion on a Mac. They do not predict phone FPS or input latency.

The Mac renderer also processed 3,600 synthetic frames at 120 FPS and 1,500 silent Opus packets in 30 seconds with zero reported frame drops or rejections. This matches the prior local playback result.

Run the following from the repository root. The first check exercises 100,000 randomized buffers with varying offsets. The second takes an Annex B stream, checks every detected delimiter against the previous scanner, and prints CPU timings.

```sh
mkdir -p .build
clang -O2 -g -fsanitize=address,undefined Tests/Native/AnnexBCheck.c -o .build/annex-check
.build/annex-check
clang -O3 Tests/Native/AnnexBCheck.c -o .build/annex-bench
.build/annex-bench /path/to/fixture.h264
bash Scripts/Checks/test-mac-playback.sh 120 30
```

## Audio buffer reuse

The Mac host converts interleaved or planar 48 kHz stereo input directly into reusable 960-frame Opus input storage. The encoder copies only the output bytes used by the packet. Tests verify identical compressed output for aligned packets and uneven capture chunks, plus stereo channel order and handling of clipped or non-finite PCM samples.

The Mac viewer returns buffers to a per-session pool when AVAudioPlayerNode reports that it consumed the data. The pool holds at most twelve 960-frame buffers. Larger packets use temporary buffers. A completion from a closed session cannot decrement the next session's queue. In the 30-second synthetic 120 FPS run, the viewer scheduled 1,500 silent packets using three AVAudioPCMBuffer allocations. The previous implementation allocated one per scheduled packet. The queue peaked at 2,880 frames per channel, drained at the end, and the renderer reported zero rejections or drops across 3,600 video frames.

On Android, Opus output goes directly from the MediaCodec buffer to AudioTrack on the audio worker. At 48 kHz stereo with 16-bit samples this removes 192,000 bytes of intermediate PCM array copies per second of decoded audio. With sound enabled, **Stream statistics** shows the duration accepted by AudioTrack and its cumulative underrun count for the current player. These counters cannot measure audible quality or audio/video synchronization.

The Android audio worker requests audio scheduling priority. After AudioTrack reports a new underrun, the worker can gather up to 40 ms of PCM-equivalent samples before resuming, with a 40 ms timeout and a one-second cooldown. Video does not wait for this reserve. Recovery can add a short pause when packets are late.

The local Android emulator replayed 720p H.264 and silent Opus over dedicated TLS. The direct-buffer version without the priority and recovery changes reported 83 underruns over 22 seconds written, then 33 over 18 seconds after muting and enabling sound again. With both changes enabled it reported 24 over 26 seconds and 7 over 17 seconds respectively. The runs had different host loads and durations. These are diagnostic observations from a software emulator with audio output disabled, not a controlled measurement of physical sound or proof of synchronized playback.
