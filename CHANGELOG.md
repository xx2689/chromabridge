# Changelog

All notable changes to ChromaBridge will be documented in this file.

## [0.3.0] - 2026-12-28

### Added (Ultra-Low-Latency Native Cursor Channel)
- **Independent 250 Hz Native Cursor Overlay (`macos/CursorServer.swift`, `windows/cursor.go`)**: Separates the mouse cursor from the HEVC video pipeline via an outbound-initiated UDP side-channel (`TCP_PORT + 1`, default `48101`, requiring zero Windows Firewall rules).
  - Once Windows sends its `CBHI` handshake, macOS dynamically disables baked video cursors (`CGDisplayStream.showCursor = false`) and streams 16-byte normalized cursor position packets at up to `250 Hz` while on the virtual display (`40 Hz` when on other displays), plus real macOS cursor shapes (`NSCursor.currentSystem`, premultiplied BGRA32 + raw DEFLATE ~300 B single packet) on change.
  - Windows renders the real macOS cursor with a Per-Monitor DPI v2 aware click-through topmost layered window (`WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOPMOST | WS_EX_NOACTIVATE`), cutting mouse-to-photon latency from `~50–65 ms` down to **`~3–6 ms`** and eliminating video encoding/decoding overhead when merely moving the mouse over static code.
  - 100% backward compatible: if an older Windows receiver does not handshake on UDP, macOS automatically retains the video-baked cursor.

### Improved
- **Lower Video Swapchain Queue (`windows/main.go`)**: Reduced `mpv` DXGI swapchain depth from `--swapchain-depth=2` to `--swapchain-depth=1`, trimming an additional full frame (`~13–17 ms`) from window-drag and scrolling latency.

## [0.2.3] - 2026-12-25

### Added & Fixed (Signing Persistence, Permission UX & Startup Reliability)
- **Persistent Local Code Signing (`scripts/setup-local-signing.sh`, `macos/build.sh`)**: Added a one-time helper to create a local 10-year Code Signing certificate (`ChromaBridge Local Signer`) in the login keychain. `macos/build.sh` now signs `ChromaBridgeSender` (`io.chromabridge.sender`) and `ChromaBridge.app` (`io.chromabridge.app`) explicitly (replacing deprecated `--deep`), auto-selecting `CHROMABRIDGE_SIGN_IDENTITY` → `Developer ID Application` → `ChromaBridge Local Signer` → ad-hoc `-`, so local rebuilds preserve macOS Screen Recording permissions permanently.
- **Native Screen Recording Alert & Fast Permission Detection (`macos/main.swift`, `cli/chromabridge`, `macos/MenuBar.swift`)**: `ChromaBridgeSender` now checks `CGPreflightScreenCaptureAccess()` at startup before creating a virtual display and exits fast with code `2`; `ChromaBridge.app` catches exit code `2` and displays a bilingual (EN/ZH) native alert explaining how to refresh Screen Recording permissions (remove `-` and re-add `+` after ad-hoc updates) with a one-click **Open System Settings** button.
- **Startup Race Fix (`cli/chromabridge`)**: Tracked the exact spawned `sender_pid=$!` and checked liveness with `kill -0` after `0.25s` instead of racing `pgrep -x ChromaBridgeSender` before `nohup` finished `exec`, eliminating false `"ChromaBridgeSender failed to start"` popups on cold launch.
- **CI Optional Apple Developer ID Support (`.github/workflows/release.yml`)**: Added optional `MACOS_CERT_P12` / `MACOS_CERT_PASSWORD` / `MACOS_SIGN_IDENTITY` secrets support for signed releases without breaking zero-config ad-hoc builds.

## [0.2.2] - 2026-12-09

### Fixed (Eliminate False-Positive Congestion Drops on Active Scrolling/Dragging)
- **Tuned `SO_NWRITE` Congestion Guard (`macos/Server.swift`)**: Raised `SO_SNDBUF` from `64 KB` to `256 KB` (large enough for a full 4:4:4 IDR keyframe without blocking `sendQueue`, while still halving the legacy `512 KB` buffer) and raised the `SO_NWRITE` threshold from `16 KB` to `128 KB`, requiring **3 consecutive frames** (~40 ms) of sustained kernel backlog outside a `150 ms` post-IDR grace window before dropping frames. Eliminates false-positive drops and IDR recovery hitches during normal `3–15 Mbps` scrolling/window dragging over Wi-Fi while preserving zero-backlog protection.

## [0.2.1] - 2026-12-09

### Fixed (Zero-Backlog Latency Under Continuous High-FPS Content)
- **macOS Kernel-Level Zero-Backlog TCP Guard (`Server.swift`)**: Reduced `SO_SNDBUF` from `512 KB` to `64 KB` and added macOS `SO_NWRITE` kernel send-queue inspection (`16 KB` threshold) plus `maxPendingPackets = 2`. Previously, continuous 75 Hz repaints (e.g. spreadsheets, animated web tabs, or video) on a `75.000 Hz` virtual display feeding a `74.97 Hz` Windows VSync consumer could silently accumulate hundreds of small P-frames inside the `512 KB` socket buffer without triggering frame drops, building up 1+ seconds of FIFO lag.
- **Keyframe Storm Protection (`Server.swift`)**: Prevented congested P-frame drops from repeatedly spamming full 4:4:4 IDR keyframes while the socket is still backed up; recovery IDR requests now wait for the send queue to drain (`needKeyFrameOnDrain`) with a `250 ms` cooldown.
- **Windows `mpv` Demuxer Queue Cap (`windows/main.go`)**: Added `--demuxer-max-bytes=64KiB --demuxer-max-back-bytes=0` alongside `--no-cache` so `mpv` cannot silently buffer up to its default `150 MiB` demuxer limit in FIFO `--untimed` mode.
- **macOS Sender Scheduling Priority (`cli/chromabridge`)**: Disabled zsh `BG_NICE` (`setopt NO_BG_NICE`) so backgrounded `ChromaBridgeSender` runs at normal `nice = 0` instead of being deprioritized to `nice = +5`.

## [0.2.0] - 2026-12-05

### Improved (Smoothness & Frame Pacing)
- **macOS Zero-Drop Capture Cadence**: Set `CGDisplayStream.minimumFrameTime = 0` and `queueDepth = 4` so virtual display VSync callbacks are never rejected due to sub-millisecond OS timer jitter, cutting median M1 4:4:4 encode latency from `9.2ms` down to `6.0ms` (`p95 8.3ms`) while locking capture cadence to the display's exact refresh interval.
- **macOS Real-Time Priority & Network QoS**: Enabled `ProcessInfo.beginActivity(.latencyCritical)`, `kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality`, and `SO_NET_SERVICE_TYPE = NET_SERVICE_TYPE_VI` (WMM Interactive Video QoS) on the TCP stream socket.
- **Windows Single-Pass GPU + VSync Frame Pacing**: Switched `mpv` to `--vo=gpu --gpu-dumb-mode=yes --dither-depth=no --swapchain-depth=2` with `--d3d11-sync-interval=1`, reducing Intel iGPU rendering from 5 passes (`5.38ms`) to a single YUV444→RGB pass (`3.04ms`, **-44%**) and eliminating Windows DWM flip-discard judder during rapid window dragging.
- **Windows Decoder Speed**: Fixed `--profile=low-latency` overriding CPU decoder thread count (`--vd-lavc-threads=4 --vd-lavc-o=thread_type=slice` now properly enables 4-thread zero-frame-delay HEVC WPP decoding at `~2.5ms/frame`, made the default for Intel/AMD/generic GPUs while preserving `nvdec` on NVIDIA and explicit `--decoder=qsv`).
- **Built-in Wi-Fi / AWDL Jitter Diagnostics**: Added gateway ping + `awdl0` detection to `chromabridge doctor` and documented how to avoid macOS AWDL's ~530ms / 90ms Wi-Fi off-channel spikes.

## [0.1.0] - 2026-12-05

### Added
- **Unified macOS App (`ChromaBridge.app`)**:
  - Virtual display creation (`CGVirtualDisplay`) with persistent virtual EDID and BT.709 color primaries
  - Event-driven zero-copy capture (`CGDisplayStream` + `IOSurface`, `0.0%` CPU & `~0.14 Mbps` idle)
  - Hardware HEVC RExt 4:4:4 encoding (`VideoToolbox`, `HEVC_Main444_AutoLevel`, zero B-frames, `MaxFrameDelayCount=1`, AUD immediate flush)
  - Hot-switch display parking (`SIGUSR1` / `SIGUSR2`) that preserves macOS windows when switching to Windows
  - Native menu bar switcher with global toggle hotkey (`Cmd + Option + Shift + W`), live `Language / 语言` switcher (`Auto / English / 简体中文`), custom app icon, and bundled CLI
- **Self-Bootstrapping Windows Receiver (`ChromaBridge-windows-amd64.exe`)**:
  - Automatic first-run portable `mpv` download & extraction
  - Auto GPU decoder selection (`hevc_qsv` via Intel oneVPL on Intel GPUs, `nvdec` on NVIDIA, slice-threaded CPU fallback elsewhere)
  - Topmost borderless fullscreen (`--ontop --focus-on=all`), keep-awake, auto-reconnect, and local hotkeys (`Alt+F4` / `Ctrl+Alt+Q` clean exit, `Ctrl+Alt+F` fullscreen toggle, `Ctrl+Alt+M` minimize)
- **CLI, Installers & AI Auto-Deploy**:
  - `chromabridge {init|mac|win|toggle|menu|off|status|doctor}` with optional automatic Deskflow pause/resume
  - One-line installers (`scripts/install-mac.sh`, `scripts/install-win.ps1`, `scripts/deploy-via-ssh.sh`) and AI agent runbook (`docs/AGENT_DEPLOY.md`)
