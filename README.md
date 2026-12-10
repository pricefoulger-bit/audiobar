# AudioBar

Native macOS menu bar audio switcher with optional two-Mac Bluetooth handoff. Swift/AppKit, zero external dependencies, MIT licensed.

![AudioBar panel](screenshot.png)

AudioBar switches default output (plus alert/system output) and input devices, adjusts volume, mute, and balance, and disconnects or pulls paired Bluetooth headphones from a peer Mac over Tailscale (`100.64.0.0/10` or `fd7a:`).

AudioBar never records audio and never requests microphone access. macOS may prompt for Bluetooth and incoming local-network permissions on first launch.

## Build & Test

Requires macOS 14+ and Xcode Command Line Tools (`swiftc`, `codesign`).

```bash
./build.sh   # writes ad-hoc signed build/AudioBar.app
./test.sh    # runs static checks and unit tests
```

## Install

Run on the first Mac (generates and prints a shared secret), then pass that secret on the second Mac. `<peer-host>` is a hostname or Tailscale IPv4/IPv6 address:

```bash
# Mac 1
./install.sh mac-mini

# Mac 2
./install.sh macbook-air <secret>
```

Re-run `./install.sh` with no arguments to rebuild and relaunch `~/Applications/AudioBar.app` without changing `~/Library/Application Support/AudioBar/config.json`.
