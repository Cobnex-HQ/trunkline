#!/bin/bash
# Run the Mac sender against the same Kotlin UDP receiver used by the Android app.
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p .build
fixture=$(mktemp -d "$PWD/.build/udp.XXXXXX")
pid=''
cleanup() {
    if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; fi
    rm -f "$fixture"/{key,peer,challenge,done}
    rmdir "$fixture"
}
trap cleanup EXIT
(cd Apps/Kotlin && ./gradlew --max-workers=2 :desktop:installDist :shared:testClasses)
java -cp 'Apps/Kotlin/desktop/build/install/Trunkline/lib/*:Apps/Kotlin/shared/build/classes/kotlin/test' trunkline.DatagramInterop "$fixture" &
pid=$!
TEST_RUNNER_TRUNKLINE_UDP_FIXTURE="$fixture" xcodebuild -project Trunkline.xcodeproj -scheme MacClientTests \
    -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath .build/tablet-mac \
    ONLY_ACTIVE_ARCH=YES ARCHS="$(uname -m)" CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
    CODE_SIGNING_ALLOWED=YES -jobs 2 -only-testing:MacClientTests/MacDesktopTests/testKotlinUDPPlayback test
wait "$pid"
pid=''
