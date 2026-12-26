#!/bin/bash
# Exercise native rendering and silent Opus playback without screen capture.
set -euo pipefail
cd "$(dirname "$0")/../.."
fps=${1:-60}
duration=${2:-30}
case "$fps" in 60|90|120) ;; *) echo "Expected 60, 90 or 120 FPS" >&2; exit 2 ;; esac
case "$duration" in 30|60|120) ;; *) echo "Expected 30, 60 or 120 seconds" >&2; exit 2 ;; esac
mkdir -p .build
fixture=$(mktemp -d "$PWD/.build/playback.XXXXXX")
trap 'rm -f "$fixture/fixture.h264"; rmdir "$fixture"' EXIT
ffmpeg -loglevel error -f lavfi -i testsrc2=size=1280x720:rate="$fps" \
    -frames:v "$((duration * fps))" -c:v libx264 -threads 3 -preset ultrafast -tune zerolatency \
    -b:v 4000k -x264-params aud=1:keyint="$fps" -f h264 "$fixture/fixture.h264"
TEST_RUNNER_TRUNKLINE_SYNTHETIC_FPS="$fps" TEST_RUNNER_TRUNKLINE_SYNTHETIC_SECONDS="$duration" \
TEST_RUNNER_TRUNKLINE_SYNTHETIC_PATH="$fixture/fixture.h264" \
    xcodebuild -project Trunkline.xcodeproj -scheme MacClientTests \
    -configuration Debug -destination "platform=macOS,arch=$(uname -m)" \
    -derivedDataPath .build/tablet-mac ONLY_ACTIVE_ARCH=YES ARCHS="$(uname -m)" \
    CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= CODE_SIGNING_ALLOWED=YES \
    -jobs 2 -only-testing:MacClientTests/MacVideoTests test
