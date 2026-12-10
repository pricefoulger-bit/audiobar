#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
ARCH="$(uname -m)"
case "${ARCH}" in
  arm64) TARGET="arm64-apple-macos14.0" ;;
  x86_64) TARGET="x86_64-apple-macos14.0" ;;
  *) echo "Unsupported architecture: ${ARCH}" >&2; exit 1 ;;
esac

# Static invariants (Clue #21: never request mic access or start audio IO; Bug #4: IPv6 install regex)
plutil -lint "${ROOT}/Support/Info.plist" >/dev/null
if grep -q "NSMicrophoneUsageDescription" "${ROOT}/Support/Info.plist"; then
  echo "FAIL: Info.plist must not contain NSMicrophoneUsageDescription" >&2
  exit 1
fi
if grep -rnE "AudioDeviceStart|AudioDeviceCreateIOProcID|AVAudioEngine" "${ROOT}/Sources/AudioBar"; then
  echo "FAIL: AudioBar must never start audio IO" >&2
  exit 1
fi
bash -c '
  regex="^[A-Za-z0-9][A-Za-z0-9.:-]*$"
  for ok in "mac-mini" "100.64.1.2" "fd7a:115c:a1e0::1" "mac-mini.ts.net"; do
    [[ "$ok" =~ $regex ]] || { echo "FAIL: host regex rejected valid $ok" >&2; exit 1; }
  done
  for bad in "bad host" "host;rm" "-leading" ""; do
    [[ -n "$bad" && "$bad" =~ $regex ]] && { echo "FAIL: host regex accepted invalid $bad" >&2; exit 1; } || true
  done
'

TEST_BIN="${ROOT}/build/AudioBarTests"
mkdir -p "${ROOT}/build"

swiftc \
  -swift-version 6 \
  -warnings-as-errors \
  -parse-as-library \
  -target "${TARGET}" \
  -sdk "${SDK}" \
  -framework Foundation \
  -framework AppKit \
  -framework CoreAudio \
  -framework ServiceManagement \
  -framework IOBluetooth \
  -framework Network \
  -o "${TEST_BIN}" \
  "${ROOT}/Sources/AudioBar/AudioTypes.swift" \
  "${ROOT}/Sources/AudioBar/CoreAudioSystem.swift" \
  "${ROOT}/Sources/AudioBar/BluetoothAddress.swift" \
  "${ROOT}/Sources/AudioBar/AppConfig.swift" \
  "${ROOT}/Sources/AudioBar/BluetoothClient.swift" \
  "${ROOT}/Sources/AudioBar/PeerService.swift" \
  "${ROOT}/Sources/AudioBar/AudioModel.swift" \
  "${ROOT}/Sources/AudioBar/Symbols.swift" \
  "${ROOT}/Sources/AudioBar/DeviceListView.swift" \
  "${ROOT}/Sources/AudioBar/PopoverViewController.swift" \
  "${ROOT}/Tests/AudioBarTests/AudioBarTests.swift"

"${TEST_BIN}"
