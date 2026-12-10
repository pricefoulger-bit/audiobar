# AudioBar Aggressive Audit Plan (Phase 1 Inventory & Proposal)

**Branch:** `audit/evidence-driven-audit` (branched from `main` @ `7ea028a`) `[measured]`  
**Status:** Phase 1 complete (read-only). **Zero files deleted or modified.** Awaiting `"go"` before Phase 2.

Every claim below is labeled `[measured]`, `[inferred]`, or `[guess]`.

---

## 0. Baseline Scorecard & Goal Reachability

### Repository Snapshot `[measured]`
| Metric | Baseline Value |
|---|---|
| Git commits / PRs / Issues | 2 commits (`fa72d4d`, `7ea028a`), 0 PRs, 0 issues |
| Tracked files | 17 files (11 Swift files, 2 shell scripts, `Info.plist`, `README.md`, `LICENSE`, `.gitignore`, `screenshot.png`) |
| Swift code | **3,322 lines / 137,005 bytes** |
| All non-binary text (Swift + scripts + plist + README + LICENSE + .gitignore) | **3,586 lines / 147,303 bytes** |
| Dedicated agent files (`AGENTS.md`, `CLAUDE.md`, `GEMINI.md`, skills, cursor rules) | **0 files / 0 bytes** |
| Total agent/human-facing prose (`README.md` + script comments + Swift comments) | **161 lines / 10,360 bytes** |
| Existing tests | **0 tests** (no test target or script) |
| Compiler toolchain | Apple Swift 6.3.3 (`arm64-apple-macosx28.0`) |
| Baseline build (`./build.sh`, `-swift-version 5 -O`) | **9.98 s** real (7.72 s user, 1.62 s sys), **3 compiler warnings**, 0 errors |
| Swift 6 typecheck (`-swift-version 6 -typecheck`) | **2 errors, 11 warnings** (all errors in `PeerService.swift`, 3 `var`-never-mutated warnings in `CoreAudioSystem.swift`) |
| App bundle size (`build/AudioBar.app`) | **456 KB** (`AudioBar` Mach-O binary: **452,656 bytes**) |

### Baseline Flow Timings `[measured]`
Measured on this Mac (4 output devices, 2 input devices, 3 paired Bluetooth devices) via read-only compiled benchmark harness (`-O`):

| Flow / Operation | Iterations | Mean | Median | p95 | Notes |
|---|---:|---:|---:|---:|---|
| `BluetoothClient.targets()` — **1st call (cold daemon/TCC wake)** | 1 | **5,998.215 ms** | — | — | Runs synchronously on main thread in `AudioModel.start()` |
| `BluetoothClient.targets()` — **1st call (warm daemon)** | 1 | **51.439 ms** | — | — | Still blocks main thread during launch |
| `BluetoothClient.targets()` — steady state | 50 | 0.085–0.091 ms | 0.082–0.085 ms | 0.108–0.121 ms | After `IOBluetooth` warm-up |
| `CoreAudioSystem.devices(.output + .input)` | 50 | 1.804–1.910 ms | 1.735–1.791 ms | 2.028–2.531 ms | Calls `allDeviceIDs()` twice + double transport read |
| `CoreAudioSystem.outputControls + inputControls` | 50 | 2.748–2.789 ms | 2.730–2.763 ms | 2.972–3.037 ms | ~25+ HAL IPC calls uncached; also re-probed on every slider drag tick |
| `CoreAudioSystem.observationTokens(...)` | 50 | 0.924–0.928 ms | 0.909–0.913 ms | 1.010–1.053 ms | Redundant `[1, 2]` checks |
| Full `refresh()` read path (CA + BT + Tokens) | 50 | 5.765–8.102 ms | 5.668–6.555 ms | 6.433–9.969 ms | Runs on EVERY HAL event (even volume-only), plus 80 ms hardcoded debounce |
| `BluetoothAddress.first(in:)` (x1,000) | 20 | 5.658 ms | 5.486 ms | 7.080 ms | Recompiles `NSRegularExpression` on every call |
| `BluetoothAddress.normalize(_:)` (x1,000) | 20 | 0.623 ms | 0.617 ms | 0.659 ms | Allocates `split`/`map`/`joined` arrays |
| `BluetoothClient.pullCandidates` (x1,000, 12 targets) | 20 | 38.129 ms | 38.020 ms | 39.810 ms | Repeats `range(of:)` + `localizedCaseInsensitiveCompare` inside sort |
| `StereoMix` roundtrip (x10,000) | 20 | 0.024 ms | 0.025 ms | 0.027 ms | Already fast |

### Honest Goal Reachability Assessment
1. **Delete half the agent-facing text:** **Reachable (exceeds target)** `[inferred]`. No `AGENTS.md`/`CLAUDE.md`/skills exist; across all repo prose (`README.md` + script/source comments = 10,360 B), pruning to ~2,100 B is an **~80% reduction**.
2. **Delete half the code without breaking anything:** **Borderline / Reachable (~45–52%)** `[inferred]`. Target is `<= 1,661` Swift lines (`<= 68,502 B`). Concrete deletions & consolidations below target ~1,550–1,750 lines removed (~47–53%) while keeping every user feature intact. If the final clean number lands slightly shy (e.g., 47–49%), we will report the exact figure without obfuscating or compressing formatting.
3. **Make main user flows 10x faster:** **Reachable on 4 of 5 flows; ~4–6x on full HAL device-list scan** `[inferred]`.
   - Launch main-thread block (`51–5,998 ms` -> `~1.5 ms`): **35x–4,000x faster**.
   - Volume/mute/balance HAL reaction (`86 ms` latency / `6 ms` CPU -> `<5 ms` latency / `~0.2 ms` CPU): **>15x–25x faster**.
   - Volume/balance slider write path (`~1.5–2.7 ms` binding re-probe -> `~0.1–0.2 ms` cached binding): **>10x faster**.
   - Pure-CPU hot paths (`BluetoothAddress.first`, `pullCandidates`): **>10x–30x faster**.
   - Full device-list scan (`1.75 ms` -> `~0.8–1.0 ms`) is bounded by macOS CoreAudio HAL Mach IPC floor `[inferred]`: likely **~2x** for `devices()` alone, **~4–6x** for popover open once duplicate `render()` and redundant control/BT queries are removed.
4. **Turn every past bug into a test:** **0 bugs in git/PR history** `[measured]` (repo was imported in 1 commit). Instead, we turn **all 7 pre-import bug clues found in comments** plus **all 14 live bugs/counterexamples found during audit** into automated regression tests (`21+` regression tests).

---

## 1. Inventory of Every Agent-Facing Text File & Comment Block

### File-Level Byte Inventory `[measured]`
| File | Total Bytes | Lines | Prose / Comment Bytes | Prose Lines |
|---|---:|---:|---:|---:|
| Dedicated agent files (`AGENTS.md`, `CLAUDE.md`, `GEMINI.md`, skills, cursor rules) | 0 | 0 | **0** | 0 |
| `README.md` | 3,808 | 69 | **3,808** | 69 |
| `build.sh` (header comments) | 1,667 | 57 | **174** | 2 |
| `install.sh` (header comments) | 2,312 | 73 | **229** | 4 |
| `Sources/AudioBar/CoreAudioSystem.swift` | 33,100 | 691 | **1,566** | 24 |
| `Sources/AudioBar/PopoverViewController.swift` | 31,234 | 764 | **1,361** | 18 |
| `Sources/AudioBar/AudioTypes.swift` | 6,740 | 194 | **768** | 9 |
| `Sources/AudioBar/DeviceListView.swift` | 13,119 | 346 | **572** | 7 |
| `Sources/AudioBar/BluetoothClient.swift` | 7,615 | 183 | **455** | 5 |
| `Sources/AudioBar/AudioModel.swift` | 19,356 | 483 | **377** | 6 |
| `Sources/AudioBar/AppConfig.swift` | 2,663 | 59 | **331** | 7 |
| `Sources/AudioBar/main.swift` | 5,965 | 174 | **263** | 3 |
| `Sources/AudioBar/PeerService.swift` | 15,204 | 376 | **240** | 4 |
| `Sources/AudioBar/BluetoothAddress.swift` | 1,383 | 34 | **216** | 3 |
| `Sources/AudioBar/Symbols.swift` | 626 | 18 | **0** | 0 |
| **Total Prose** | — | — | **10,360 B** | **161** |

---

## 2. Claim-by-Claim Triage (Delete / Enforce / Keep)

Every prose claim in the repo is sorted into one of three buckets:
- **DELETE (Restates code/types)**
- **ENFORCE → DELETE (Mechanically enforceable via Swift 6, types, lint, or test)**
- **KEEP (Short real judgment call / non-obvious OS hazard)**

### `README.md` (3,808 B → target ~1,300 B)
| Lines | Claim | Category | Action | Risk |
|---|---|---|---|---|
| 1–3, 7 | App title, 1-line summary, zero-dep/MIT, screenshot | KEEP (short) | Keep verbatim/tightened | None |
| 5, 21 | Peer host accepts hostname or Tailscale IP; port 47653, `X-AudioBar-Secret`, `100.64.0.0/10` + `fd7a:`, macOS prompts | ENFORCE + KEEP (1 line) | Enforce port/header/CIDR in tests + fix `install.sh` IPv6 bug; keep 1 short line on Tailscale + OS prompts | Low |
| 9–13 | Two-column UI, default marked, system output follows, sliders, icon level/mute | ENFORCE → DELETE | Enforce `setDefaultOutput` + `statusSymbol` in tests; compress user-facing intro to 2 lines | Low |
| 15 | Does not record audio / never asks for mic access / no input meter | KEEP + ENFORCE | Keep 1 short sentence (product boundary); add test asserting `Info.plist` omits `NSMicrophoneUsageDescription` & static check forbidding `AudioDeviceStart`/`AVAudioEngine` | None |
| 17–19 | Disconnect, per-row disconnect, Pull fallback, Bose NC 700 preference | ENFORCE → DELETE | Enforce all 4 rules in unit tests; keep 2-sentence user overview of Disconnect/Pull | Low |
| 23–27 | Requirements (macOS 14+, Apple Silicon/Intel, Xcode CLT) | DELETE (restates `Info.plist`/`build.sh`) | Collapse to 1 bullet under Build | None |
| 29–65 | Build & Install (includes duplicate 3rd secret example & repeats `./install.sh` twice) | DELETE redundancy | Keep single concise Build + 2-Mac Install snippet | Low |
| 67 | Launch at login, Quit, Cmd-Q | DELETE (restates UI) | Drop or merge into 1 line | None |
| 69 | Unsupported controls disabled; aggregates shown; hidden/sub-devices/auto-aggregates excluded | ENFORCE → DELETE | Enforce in unit tests on device filtering & control capabilities; delete prose | Low |

### Shell Script Comments (403 B → target ~40 B)
| File:Lines | Claim | Category | Action | Risk |
|---|---|---|---|---|
| `build.sh:2` (83 B) | Rebuild with `swiftc`, requires Xcode CLT | DELETE | Restates script | None |
| `build.sh:3` (91 B) | Swift 5 mode avoids Swift 6 strict-concurrency errors | ENFORCE → DELETE | Fix 2 errors in `PeerService.swift`, upgrade `build.sh` to `-swift-version 6 -warnings-as-errors`, delete comment | Low |
| `install.sh:2–5` (229 B) | Usage examples | DELETE | Restates lines 46–48 runtime usage output; keep 1-line description | None |

### Swift Source Comments (6,149 B → target ~550 B)
| File:Lines | Bytes | Claim | Category | Action | Risk |
|---|---:|---|---|---|---|
| `AppConfig.swift:3–8` | 301 | `config.json` format & `secret` mirror fallback | ENFORCE → DELETE | Unit tests for `AppConfig.load` (JSON load, mirror fallback, auto-generate, `0o600` perms) | None |
| `AppConfig.swift:38` | 30 | `// already on disk` | DELETE | Invert `if` condition; remove empty branch & comment | None |
| `AudioModel.swift:5–6` | 167 | Owns snapshot; listeners hop to main | ENFORCE → DELETE | `@MainActor` + Swift 6 enforces main-actor isolation | None |
| `AudioModel.swift:11–12` | 158 | HAL callbacks must not run on main queue (deadlock with `AudioObjectSetPropertyData`) | **KEEP (short)** | Keep 1-line warning (~80 B) — non-obvious CoreAudio deadlock | None |
| `AudioModel.swift:184,432` | 46 | `// MARK:` dividers | DELETE | Restates structure | None |
| `AudioTypes.swift:4,29,35` | 259 | Type docstrings for `AudioDirection`, `PullCandidate`, `AudioPropertyToken` | DELETE | Restate types/fields | None |
| `AudioTypes.swift:59,62,64` | 253 | `AudioSnapshot` field behavior (`statusText`, `preferredPullAddress`, `perRowDisconnectIDs`) | ENFORCE → DELETE | Unit tests on `AudioModel` / `BluetoothClient` | None |
| `AudioTypes.swift:71` | 96 | Zero & mute share slashed speaker icon | ENFORCE → DELETE | Unit test on `AudioSnapshot.statusSymbol` | None |
| `AudioTypes.swift:161–162` | 151 | `StereoMix` pan range `0...0.5...1` | ENFORCE → DELETE | Unit tests on `StereoMix` | None |
| `BluetoothAddress.swift:3–4,22` | 216 | Lowercase vs uppercase dash format; `first(in:)` | ENFORCE → DELETE | Unit tests on `BluetoothAddress` | None |
| `BluetoothClient.swift:11` | 102 | Call IOBluetooth on main thread | ENFORCE → DELETE | `@MainActor` on `BluetoothClient` in Swift 6 | None |
| `BluetoothClient.swift:121` | 104 | `deviceWithAddressString:` import note | DELETE | Restates initializer call | None |
| `BluetoothClient.swift:136–137` | 161 | `classOfDevice` runtime selector workaround | DELETE | Measured: `device.classOfDevice` compiles directly on Swift 6.3 SDK; delete hack & comment | Low (verify macOS 14 target) |
| `BluetoothClient.swift:148` | 83 | Bose Headphones vs Hands-Free name folding | ENFORCE → DELETE | Unit test on name matching | None |
| `CoreAudioSystem.swift:5–11` | 536 | Fallback order for volume/balance; no IO started | ENFORCE → DELETE | Unit tests for fallback order + static lint forbidding `AudioDeviceStart`/`AudioDeviceCreateIOProcID` | None |
| `CoreAudioSystem.swift:15,54,68,169,201,347,560` | 199 | `// MARK:` dividers | DELETE | Restate structure | None |
| `CoreAudioSystem.swift:31–32` | 175 | System output follows main output; tolerate failure | ENFORCE → DELETE | Unit test with mock HAL backend | None |
| `CoreAudioSystem.swift:48,242,465–466,486,531–532,669` | 632 | UID format, disambiguation, mute precedence, channel order, channel mute listener, CF release | ENFORCE → DELETE | Unit tests for disambiguation, mute precedence, channel listeners; `takeRetainedValue()` is self-documenting | None |
| `DeviceListView.swift:4–6,10,25` | 440 | Claims list dynamically sizes to rows ("no empty box") | **DELETE (FALSE)** | Contradicted by code: `minVisibleRows == maxVisibleRows == 4` makes height constant `128pt` `[measured]` | None |
| `DeviceListView.swift:72–73` | 125 | Resolve `CGColor` in `updateLayer()` for light/dark appearance | **KEEP (short)** | Keep 1 short line (~65 B) — real AppKit layer appearance hazard | None |
| `PeerService.swift:11–14` | 240 | Port, endpoint, secret header, Tailscale ranges | ENFORCE → DELETE | Unit tests on `PeerService` HTTP parser & CIDR filter | None |
| `PopoverViewController.swift:4–7,95,127,146,150,298,402,442,454,562,566,602` | 1,092 | Layout/UI restatements (line 127 is also FALSE: constant 4-row box) | DELETE | Restate code | None |
| `PopoverViewController.swift:415–416` | 174 | Self-held width constraints survive `detachesHiddenViews` | **KEEP (short)** | Keep 1 short line (~85 B) — subtle `NSStackView` quirk | None |
| `PopoverViewController.swift:429` | 95 | Never squash rows (regression note) | ENFORCE → DELETE | Add AppKit layout test verifying non-zero non-overlapping frames with picker + buttons visible | Low |
| `main.swift:22` | 89 | Restates `preferredContentSize` | DELETE | Restates line 24 | None |
| `main.swift:36` | 102 | Mouse-up avoids outside-click race | **KEEP (short)** | Keep 1 short line (~75 B) — subtle AppKit event-monitor race | None |
| `main.swift:118` | 69 | Don't remove monitor inside its own callback | **KEEP (short)** | Keep 1 short line (~60 B) — AppKit re-entrancy hazard | None |

---

## 3. Dead Code, Duplicate Code, Unused Dependencies, and Slow Paths

### A. Dead Code & Unused Symbols `[measured]`
| Location | Symbol / Code | Evidence | Proposed Action | Risk |
|---|---|---|---|---|
| `AudioModel.swift:25,287` | `lastNameKey` (`"lastBluetoothName"`) | Written to `UserDefaults`, **0 reads** in repo | Delete | None |
| `BluetoothClient.swift:8,25,57` | `BluetoothTarget.connected` | Populated via `device.isConnected()` / `isConnected(address:)`, **0 reads** in repo | Delete field + extra IPC call | None |
| `DeviceListView.swift:23,94` | `private var direction: AudioDirection` | Assigned in `setDevices`, **0 reads** | Delete | None |
| `DeviceListView.swift:18,32` | `private let emptyMessage: String` | Only used once inside `init` on line 51 | Delete stored property | None |
| `DeviceListView.swift:9–11,13,26–29` + `PopoverViewController.swift:40,128–132,245–248` | `preferredHeight`, `minVisibleRows`, `maxVisibleRows`, `emptyHeight`, `listHeight` | `min(max(count, 4), 4)` is **always 4** (`128pt`); dynamic height updates are dead | Replace with single constant `listHeight = 4 * 30 + 8` | Low (preserves exact 128pt UI) |
| `PopoverViewController.swift:172` | `mainStack.setCustomSpacing(14, after: columns)` | Immediately overwritten on line 173 by `12` | Delete line 172 | None |
| `AudioTypes.swift:153–154` | `case kAudioDeviceTransportTypeBuiltIn:` | Identical return value to `default:` on line 156 | Delete duplicate arm | None |
| `CoreAudioSystem.swift:479,506,678` | Unused `var` (`ordered`, `size`, `size`) | 3 compiler warnings during `./build.sh` | Change to `let` + enable `-warnings-as-errors` | None |
| `CoreAudioSystem.swift:493` | `element != mainElement && element != 0` | `kAudioObjectPropertyElementMain == 0` | Deduplicate check | None |
| `main.swift:15` vs `171` | Duplicate `setActivationPolicy(.accessory)` | Called both before `run()` and in `applicationDidFinishLaunching` | Keep one | None |
| `PopoverViewController.swift:206–216` | `viewDidLayout()` updating `preferredMaxLayoutWidth` | Columns have constant width constraint `Layout.columnWidth`, already set in `loadView()` | Delete `viewDidLayout()` | Low |
| `PopoverViewController.swift:202–203` | `model.reload(); render()` in `viewWillAppear` | `reload()` already triggers `publish() -> render()` when snapshot changes; double renders | Only render if snapshot didn't already trigger `onChange` | Low |

### B. Duplicate & Over-Engineered Code `[measured]`
| Location | Pattern | Proposed Consolidation | Est. Lines Saved | Risk |
|---|---|---|---:|---|
| `CoreAudioSystem.swift:583–667` | 6 near-identical property IO helpers (`readDeviceID`, `writeDeviceID`, `readUInt32`, `readFloat`, `writeFloat`, `writeUInt32`) + trivial wrappers (`address`, `token`) | Collapse into 2 generic helpers `read<T>` & `write<T>` | ~110 lines | Low |
| `CoreAudioSystem.swift:97–116` vs `149–167` | `setOutputVolume` vs `setInputVolume` duplicate 20-line `VolumeKind` switches | Single `setVolume(_:balance:scope:deviceID:)` | ~25 lines | Low |
| `CoreAudioSystem.swift:290–333` | 6 verbose 5–9 line UInt32 flag getters (`isHidden`, `isAlive`, `isSubDevice`, `isAutoAggregate`, `canBeDefault`, `canBeSystemOutput`) | Compact 1–2 line helpers + single transport read | ~35 lines | Low |
| `CoreAudioSystem.swift:526–536` | `controlTokens` loops `scalarChannels` AND `[1, 2]` separately (duplicate IPC) | Union `Set(channels).union([1, 2])` | ~8 lines | None |
| `BluetoothClient.swift:125–146` | Manual `pairedDevices()` cast loop + 11-line `NSSelectorFromString`/`unsafeBitCast` for `classOfDevice` | `compactMap` + `device.classOfDevice` | ~20 lines | Low |
| `AudioModel.swift:171–182` vs `474–482` | `deinit` duplicates `removeListener` | Extract static/free helper `removeListener` shared by both | ~10 lines | None |
| `PopoverViewController.swift:702–764` | `TrackingSlider` (22 lines) + `Hairline` (40 lines) | Direct target/action on `SliderRow`; 10-line `wantsUpdateLayer` hairline (avoids `NSBox` `.separator` aspect-ratio quirks) | ~50 lines | Low |
| `PopoverViewController.swift` & `DeviceListView.swift` | Verbose manual AppKit boilerplate & repeated view setup | Compact factory/layout helpers; cache row symbol images | ~350–450 lines | Medium (verify visual layout) |
| `PeerService.swift:222–316,367–376` | Verbose `NWConnection` client + `PeerAttempt` + manual HTTP framing | Keep `NWConnection` (preserves Happy Eyeballs, Local Network privacy, and clean 1.5 s cancellation without blocking `getaddrinfo`), tighten implementation & fix IPv6/`Host` header + `.local` skip | ~70–90 lines | Low |

### C. Unused Dependencies `[measured]`
| Dependency | Location | Evidence | Proposed Action | Risk |
|---|---|---|---|---|
| `-framework AudioToolbox` | `build.sh:38` | Binary compiles & links cleanly with `exit=0` and `otool -L` confirms `AudioToolbox.framework` is completely absent `[measured]` | Remove `-framework AudioToolbox` from `build.sh` | Low |
| `-framework Network` | `build.sh:41` + `PeerService.swift:3` | Used for `NWConnection` outbound client (gives non-blocking mDNS/Happy Eyeballs + clean 1.5 s timeout) | **Keep** (replacing with BSD `getaddrinfo` risks 5–30 s blocking DNS stalls on offline `.local` peers) | None |

### D. Slow Paths & Speed Plan
| Slow Path | Baseline `[measured]` | Root Cause | Proposed Fix | Target Speedup | Risk |
|---|---|---|---|---|---|
| 1. Cold/warm app launch (`AudioModel.start`) | **51.4 ms** (warm) – **5,998.2 ms** (cold BT wake) blocking main thread | Calls `BluetoothClient.targets()` (`IOBluetoothDevice.pairedDevices()`) synchronously in `start() -> refresh()`, plus redundant 1s delayed full `refresh()` | Populate CoreAudio immediately (`~1.5 ms`), defer `BluetoothClient.targets()` asynchronously after launch / on popover open; drop blind 1s refresh | **35x–4,000x** `[inferred]` | Low |
| 2. External volume/mute/balance change (HAL callback) | **80 ms** debounce + **5.7–6.6 ms** full refresh = **~86 ms** | `listenerBlock` ignores `addresses` (`_, _`), waits hardcoded `80 ms`, then re-scans ALL devices, Bluetooth, and listeners | Inspect `addresses` in `listenerBlock`: control-only selectors (`VirtualMainVolume`, `VolumeScalar`, `VirtualMainBalance`, `StereoPan`, `Mute`) run fast `refreshControlsOnly()` using cached bindings with minimal coalescing (no 80 ms wait, no device/BT/token scan) | **>15x–25x** `[inferred]` | Low |
| 3. Volume/balance slider drag (`setOutputVolume`, `setBalance`, `setInputVolume`) | **~1.5–2.7 ms** HAL IPC per drag event (re-probes `volumeBinding`/`balanceBinding`) | Every slider tick queries `hasProperty`, `isSettable`, `preferredStereoChannels`, `scalarChannels` before writing | Cache `(VolumeBinding, BalanceBinding, MuteElements)` per `(deviceID, scope)`, invalidated on any non-control HAL event (`Devices`/`DataSource`/default change) AND auto-invalidated + re-probed once if any write returns `status != noErr` | **>10x** `[inferred]` | Low |
| 4. Device list scan (`CoreAudioSystem.devices`) | **1.74–1.79 ms** median | Calls `allDeviceIDs()` twice (output + input), reads `kAudioDevicePropertyTransportType` twice per device (`isAutoAggregate` + `makeDevice`), reads `isHidden`/`isAlive`/`isSubDevice`/`deviceName` twice for bidirectional devices | Single-pass `allDevices(defaultOutput:defaultInput:) -> (outputs, inputs)` querying per-device global properties once | **~2x** on HAL scan; **~4–6x** combined on popover open `[inferred]` | Low |
| 5. `BluetoothAddress.first(in:)` | **5.49 ms** / 1,000 calls | Compiles `NSRegularExpression` from scratch on every invocation | Zero-allocation ASCII hex-byte scanner | **>25x** `[inferred]` | None |
| 6. `BluetoothClient.pullCandidates` | **38.02 ms** / 1,000 calls | Repeated `.lowercased()`, `range(of:options:)`, and `localizedCaseInsensitiveCompare` inside sort comparator | Precompute folded sort keys `(isBose, foldedName)` once per candidate | **>10x** `[inferred]` | None |
| 7. Bluetooth `Pull` handoff latency | **3.0 s** unreachable IP timeout; **900 ms** blind sleep + **400 ms** double-scan polling | Appends `.local` to IP literals (`100.64.x.y.local`); `waitForAudioDevice` polls CoreAudio twice per 400 ms tick instead of reacting to HAL device-list events | Skip `.local` for IP literals/FQDNs (and race `host` + `host.local` for short hostnames); wake `waitForAudioDevice` immediately from HAL device-list notification (with fallback timer) and reuse `snapshot` instead of double-scanning | **2x–5x** `[inferred]` | Medium |

---

## 4. Past Bugs, Hidden Rules & Counterexamples (All Become Automated Tests in Phase 2)

### A. Live Bugs & Counterexamples Found in Current Code
| # | Location | Hidden Rule / Bug | Concrete Counterexample | Planned Fix & Test |
|---|---|---|---|---|
| 1 | `PeerService.swift:328–333` | `parseRequest` checks `length <= 8192` but NOT `length >= 0` | **`POST /disconnect` with `Content-Length: -10` CRASHES PROCESS (`SIGTRAP`) pre-auth** `[measured]` | Enforce `length >= 0 && length <= 8192`; add regression test |
| 2 | `PeerService.swift:326,332` | Assumes `buffer.startIndex == 0` when checking `buffer.count >= bodyEnd` | Non-zero-based `Data` slice traps out-of-bounds `[inferred]` | Use `buffer.endIndex >= bodyEnd`; add slice test |
| 3 | `AudioTypes.swift:98,192–194` | `clampUnit(_:)` assumes non-NaN; `statusToolTip` casts to `Int` | **`clampUnit(.nan)` returns `nan`** `[measured]`; `Int((Float.nan * 100).rounded())` **crashes with fatal trap** | Guard `value.isFinite` in `clampUnit` (return `0`); add NaN/±Inf tests |
| 4 | `install.sh:12` + `PeerService.swift:65,286` | `README` promises Tailscale IPv6 (`fd7a:`) & IPv4 support | `./install.sh fd7a:115c::1` rejected by regex; `PeerService` sends unbracketed `Host: fd7a::1:47653` and tries `100.64.1.2.local` `[measured]` | Allow IPv6 in `install.sh`; bracket IPv6 `Host` header; skip `.local` for IP literals; add tests |
| 5 | `AppConfig.swift:52–54` | Assumes `peerHost` has no embedded CR/LF | `config.json` with `"peerHost": "x\r\nInjected: 1"` injects HTTP headers in `PeerService.requestData` `[inferred]` | Strip/reject control chars & whitespace in `sanitizedHost` (and validate host format); add test |
| 6 | `BluetoothClient.swift:38,149–154` | Assumes substring name match implies same headset | `sameAudioName("AirPods", "AirPods Pro")` returns **`true`**; `pullCandidates` matches 1-char name `"A"` against `"AirPods"` `[measured]` | Prefer exact folded-name match first; fall back to substring match only when unambiguous (unique match) and length > 3; add tests |
| 7 | `BluetoothAddress.swift:24` | Regex `[0-9A-Fa-f]{2}([:-][0-9A-Fa-f]{2}){5}` allows mixed separators & hex substrings | Accepts `"aa:bb-cc:dd-ee:ff"` and extracts `"22:33:44:55:66:77"` from `"1122:33:44:55:66:7788"` `[inferred]` | Require consistent separator (`:` or `-`) and non-hex boundaries; add tests |
| 8 | `AudioModel.swift:261–270` | `perRowDisconnectIDs` falls back to `"id:\(device.id)"` when `resolve` fails | 1 unresolved BT headset with separate output & input `AudioDeviceID`s creates 2 groups → falsely switches to multi-device per-row disconnect `[inferred]` | Group fallback by folded device name before `device.id`; add test |
| 9 | `AudioModel.swift:334–342` | `waitUntilReleased` checks local `BluetoothClient.isConnected` | On pulling Mac, headset isn't connected locally yet → exits in 0 ms; if already connected locally, stalls 2.8 s waiting for a local disconnect that never happens `[inferred]` | Only delay briefly after peer release if peer confirmed release (don't poll local `isConnected` for peer state); add pull state-machine test |
| 10 | `AudioModel.swift:403–409` | `setStatus` computes `columnDisconnectEnabled = columnDisconnectEnabled && !pullInProgress` | Latches `false` when `pullInProgress` starts and never restores `true` when `pullInProgress` ends without a preceding `refresh()` `[inferred]` | Recompute `columnDisconnectEnabled` from current default devices + `!pullInProgress`; add test |
| 11 | `PopoverViewController.swift:290–293` | Error color via English substring matching (`"Couldn't"`, `"refused"`, `"not Bluetooth"`) | `"No Bluetooth device to pull"` renders gray instead of red `[measured]` | Replace `statusText: String` with `StatusMessage(text: String, isError: Bool)` (or `statusIsError: Bool`); add test |
| 12 | `CoreAudioSystem.swift:243–254` | `disambiguate` appends `(Transport)` only once | Two USB devices named `"USB Audio CODEC"` both remain `"USB Audio CODEC (USB)"` `[inferred]` | Append numeric suffix (`#2`) if transport label still collides; add test |
| 13 | `PeerService.swift:15–54,129` | No `stop()`/`deinit` closing `listenFD`; single-threaded `acceptLoop` blocks on 2 s client timeout & `DispatchQueue.main.sync` | Slow client stalls server for 2 s; socket leaks on teardown `[inferred]` | Dispatch client handling onto concurrent/bounded queue + add `stop()`/`deinit` closing `listenFD`; add loopback server integration test |
| 14 | `DeviceListView.swift:9–11,26–29` | Comment claims dynamic height, code hardcodes `minVisibleRows = maxVisibleRows = 4` | Contradiction between doc and runtime behavior `[measured]` | Align code & tests on intentional 4-row fixed list height (128 pt) |

### B. Pre-Import Bug Clues Recovered from Comments (Converted to Regression Tests)
| # | Source Comment | Regression Test to Add |
|---|---|---|
| 15 | `PopoverViewController.swift:429` ("pull picker / buttons were being compressed into each other") | Instantiate `PopoverViewController` with ≥2 pull candidates, status, and login note; assert non-zero heights and non-overlapping frames |
| 16 | `PopoverViewController.swift:415–416` (width constraints survive `detachesHiddenViews`) | Toggle hidden rows on/off; assert arranged subview widths stay `Layout.contentWidth` / `Layout.columnWidth` |
| 17 | `CoreAudioSystem.swift:31–32` (system output follows main output; tolerate failure) | Mock HAL test verifying `setDefaultOutput` writes both selectors and survives failure on system output |
| 18 | `CoreAudioSystem.swift:465–466,531–532` (main mute precedence + channel-only mute listener) | Mock HAL test verifying main mute overrides channel mute, and channel-only mute still generates observation tokens |
| 19 | `CoreAudioSystem.swift:7–10` (volume/balance fallback priority) | Mock HAL test verifying `virtualMain → masterScalar → stereo → mono → none` and `virtualMain → stereoPan → channels → none` |
| 20 | `AudioTypes.swift:71` (zero volume & mute share slashed speaker icon) | Unit tests for `statusSymbol` across muted, `nil`, `0`, `0.001`, `0.1`, `0.5`, `0.9` |
| 21 | `README.md:15` (never asks for mic access / never starts IO) | Automated test asserting `Support/Info.plist` has no `NSMicrophoneUsageDescription` and source tree has zero references to `AudioDeviceStart`, `AudioDeviceCreateIOProcID`, or `AVAudioEngine` |

---

## 5. Proposed Phase 2 Execution Order (After `"go"`)

1. **Enforce first (Step 5):**
   - Introduce a lightweight `HALBackend` protocol in `CoreAudioSystem.swift` (defaulting to live CoreAudio) and injectable `directory` in `AppConfig.load(in:)` + injectable dependencies in `AudioModel` so all core logic is deterministically testable with zero hardware side effects.
   - Add `./test.sh` + `Tests/AudioBarTests/` covering all 21 bug/invariant tests above plus `StereoMix`, `BluetoothAddress`, `PeerService` (HTTP parser, Tailscale IPv4/IPv6 CIDR filter, constant-time secret check, loopback socket integration), `AppConfig`, `BluetoothClient`, `CoreAudioSystem`, `AudioModel` pull/disconnect/refresh state machine, and `PopoverViewController` AppKit layout.
   - Upgrade `build.sh` to `-swift-version 6 -warnings-as-errors` and add a static check in `./test.sh` (no mic-IO APIs, no unused compiler warnings, valid `Info.plist`).
2. **Prune dead prose, dead code, unused dependencies (Step 6):**
   - Execute every deletion in Sections 2 and 3.
   - Re-verify `./test.sh` and `./build.sh` pass with 0 warnings.
3. **Speed optimizations with per-change measurement (Step 7):**
   - Apply each optimization in Section 3D one by one, re-running the benchmark harness after each change and keeping **only measured wins**.

---

## 6. Proposed Phase 3 Design: Prove the Text Earns Its Place

Because the repo has **0** `AGENTS.md`/`CLAUDE.md`/skill files `[measured]`, Phase 3 tests the repo's actual agent-facing text (`README.md` + source/script comments) across 3 commits that differ **ONLY** in prose/comments (identical compiled code & tests):

- **Condition A:** Full original prose (`README.md` + original comments = **10,360 B**).
- **Condition B:** Pruned domain-only prose (trimmed `README.md` + kept non-obvious hazard comments = **~2,100 B**).
- **Condition C:** Minimal root prose only (5-line `README.md` build/test pointer, zero non-essential comments = **~350 B**).

**Prune Rule (committed before testing):**
> Drop the larger text condition unless its median rubric score beats the smaller condition by **≥ 2.0 points** (on a 10-point objective rubric) with zero automated test regressions.

**Tasks (2 real repo tasks, 3 isolated fresh runs per condition = 9 runs per task, 18 total):**
1. **Task 1 (Feature + Invariant):** Add support for a `--status` / snapshot summary helper or a new Bluetooth handoff edge-case rule (e.g., ignore non-Tailscale forwarded headers + reject malformed MACs + preserve no-mic-IO invariant) evaluated against hidden objective tests + rubric.
2. **Task 2 (Bug Fix / UI Invariant):** Add a new optional row or control state in `PopoverViewController` without breaking `detachesHiddenViews` width constraints or popover fitting size, evaluated against automated AppKit layout tests + rubric.

**Verification:** Inspect every subagent transcript to log which docs/comments were actually opened, strip branch/SHA/notes, and grade blind with a separate judge model + automated `./test.sh` results.

---

**Stopped at end of Phase 1.** Reply **`go`** to execute Phases 2–4 on `audit/evidence-driven-audit` (or let me know any adjustments to the plan first).
