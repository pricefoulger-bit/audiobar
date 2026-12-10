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

# Static invariants: valid plist, no microphone usage key, no audio-IO start APIs
plutil -lint "${ROOT}/Support/Info.plist" >/dev/null
if grep -q "NSMicrophoneUsageDescription" "${ROOT}/Support/Info.plist"; then
  echo "FAIL: Info.plist must not contain NSMicrophoneUsageDescription" >&2
  exit 1
fi
if grep -rnE "AudioDeviceStart|AudioDeviceCreateIOProcID|AVAudioEngine" "${ROOT}/Sources/AudioBar"; then
  echo "FAIL: AudioBar must never start audio IO" >&2
  exit 1
fi

# Test actual install.sh host validation (rejects bad hosts before build.sh runs) and verify its regex accepts valid IPv4/IPv6/hostnames
for bad in "bad host" "host;rm" "-leading"; do
  if "${ROOT}/install.sh" "${bad}" >/dev/null 2>&1; then
    echo "FAIL: install.sh accepted invalid host '${bad}'" >&2
    exit 1
  fi
done
INSTALL_REGEX="$(sed -n 's/.*! "\${PEER_HOST}" =~ \([^ ]*\) \]\];.*/\1/p' "${ROOT}/install.sh")"
if [[ -z "${INSTALL_REGEX}" ]]; then
  echo "FAIL: could not extract PEER_HOST regex from install.sh" >&2
  exit 1
fi
for ok in "mac-mini" "100.64.1.2" "fd7a:115c:a1e0::1" "mac-mini.ts.net"; do
  if ! [[ "${ok}" =~ ${INSTALL_REGEX} ]]; then
    echo "FAIL: install.sh regex '${INSTALL_REGEX}' rejected valid host '${ok}'" >&2
    exit 1
  fi
done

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
