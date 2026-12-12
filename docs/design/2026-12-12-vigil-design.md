# vigil — design

Status: approved 2026-12-12. The stack choice is the operator's (option B, Swift-first,
after the landscape research in `docs/research/2026-12-12-landscape.md`). Focus order:
**CLI → macOS → iOS**. Android and Windows are out of scope until those three ship.
Decisions marked *call* were delegated and can be revisited before their phase starts.

## 1. What it is

vigil is an open-source, local-first viewer for **Hikvision** and **Axis** IP cameras
and recorders. It talks to the devices directly on the LAN (or over a VPN), with no
cloud, no account, and no telemetry.

- `vigil`, a terminal tool: add and probe devices, print snapshots, follow events,
  and play **live video in the terminal**, one camera or a camera wall.
- **Vigil for macOS**: a native menu bar app with wall windows and floating
  picture-in-picture windows (the [Radio](https://github.com/pom11/Radio) pattern).
- **Vigil for iOS**: the same SwiftUI app on iPhone and iPad.

The sibling project is [gateclerk](https://github.com/pom11/gateclerk) (read-only
Hikvision ISAPI agent). vigil shares its discipline: read-only toward devices,
credentials only in the OS keychain, and a `doctor` command.

## 2. Why, and what success looks like

No open-source viewer combines native desktop/terminal live view with the vendors'
own device APIs. The research found only URL-only players (cctv-viewer,
QAnotherRTSP), servers (Frigate, go2rtc, camera.ui), and closed Mac apps (ViewCam,
uViewer). The official SDKs are closed, Windows/Linux-only, or discontinued.

Success:
- `vigil watch lobby` shows moving video in under 2 s on a LAN, in iTerm2, Ghostty,
  kitty and WezTerm, and inside tmux (degraded to block glyphs when passthrough is
  off).
- `vigil wall gate` shows a 2x2 wall of mixed Hikvision + Axis cameras in the terminal.
- The macOS app holds a 16-tile wall under 15 % CPU on Apple silicon (substreams +
  VideoToolbox), and the same layout file opens in the CLI and in the apps.

## 3. Goals, non-goals, anti-goals

**Goals:** live view (single, grid, focus); Hikvision ISAPI + Axis VAPIX natively;
correct auth (keychain, Digest, TLS pinning, app lock, no lockout loops); multiple
layouts (presets, spans, named, tours, one per display); events (motion, line
crossing, intrusion) highlighting tiles; one config + layout format across CLI and
apps; MIT, signed releases.

**Non-goals (until CLI/macOS/iOS ship):** recording/NVR duties (only on-demand
`vigil clip`); device administration (read-only, PTZ is the only opt-in write);
cloud relay (EZVIZ/Hik-Connect/Axis cloud); Android; Windows/Linux GUI.

**Anti-goals:** a credential in a config file, a log, a crash report or a fixture;
locking a camera account by retrying a bad password; Electron or webviews; telemetry;
a real LAN address, customer, or site name in the public repo.

## 4. Stack (decided)

| Layer | Choice | Why |
|---|---|---|
| Language | Swift 6.4, strict concurrency | one language for CLI + macOS + iOS; matches Radio and the hscc apps |
| RTSP | **steelbrain/IPCamKit 0.5.x** (MIT, pinned exact, mirrored to `pom11/IPCamKit` as a fork for safety) | pure Swift, no deps; H.264/H.265 NAL units for VideoToolbox; Digest MD5/SHA-256; rtsps with pinned fingerprints; ONVIF metadata + replay; tested with Hikvision |
| Decode | VideoToolbox (`VTDecompressionSession` in the CLI; `AVSampleBufferDisplayLayer` in the apps) | hardware decode, no FFmpeg in the binary |
| HTTP | URLSession with **our own Digest implementation** (no automatic credential handling) | full control for the lockout guard and TLS pinning |
| XML / JSON | Foundation `XMLParser` (ISAPI), `JSONDecoder` (VAPIX) | no deps |
| Config | TOML via `mattt/swift-toml` (MIT, TOML 1.1, Codable) *call* | human-editable; active (LebJe/TOMLKit is stale since 2025-01) |
| CLI args | `apple/swift-argument-parser` | standard |
| Keychain | Security framework (`SecItem`) | shared by the CLI and the macOS app |
| Apps | SwiftUI multiplatform, xcodegen `project.yml` | house pattern (hscc ios-app, Radio iOS) |
| Min OS | macOS 14, iOS 17 | SwiftUI APIs we need; IPCamKit needs 13/16 |

mpv is **not** used in the apps. The CLI renders frames itself (see 5.4). That keeps
it one signed binary that works in iTerm2, which mpv has no video output for. *Call:*
an optional `--engine mpv` (tile-positioned `--vo=kitty/sixel`) is the escape hatch
if a native renderer falls short on some terminal.

## 5. Architecture

```
Package.swift (repo root)
  VigilCore      models, config/TOML, layouts, Keychain, TLS pins, HTTP+Digest+lockout guard, event types
  VigilHikvision ISAPI driver          ┐ both implement DeviceDriver
  VigilAxis      VAPIX driver          ┘
  VigilStream    IPCamKit session supervisor: shared sessions, reconnect, stats, quality pick
  VigilDecode    VTDecompressionSession → CVPixelBuffer, vImage scaling (CLI only)
  VigilTerm      terminal capability detection + renderers (kitty, iTerm2, sixel, half-block, ascii)
  VigilTUI       raw-mode terminal app shell: wall grid, status row, keys
  vigil          executable (swift-argument-parser)
  VigilTestKit   FakeCam (ISAPI/VAPIX HTTP fake with Digest + lockout counter), fixtures
apps/Vigil       SwiftUI app, targets VigilMac + VigiliOS, link VigilCore/Hikvision/Axis/Stream
```

### 5.1 Device layer
`protocol DeviceDriver: Sendable` with `probe() async throws -> DeviceInfo`,
`channels() async throws -> [Channel]`, `streams(for:) -> [StreamProfile]`,
`snapshot(channel:profile:) async throws -> Data`,
`events() -> AsyncThrowingStream<DeviceEvent, Error>`, and
`ptz(_:channel:) async throws` (opt-in).

- **Hikvision ISAPI:** `/ISAPI/System/deviceInfo`, `/ISAPI/System/capabilities`,
  `/ISAPI/Streaming/channels` (camera: 101 main / 102 sub / 103 third), NVR inputs via
  `/ISAPI/ContentMgmt/InputProxy/channels`. Stream ids are **read from the device,
  never computed**, because NVR numbering differs by model and firmware. RTSP is
  `rtsp://host:554/Streaming/Channels/<id>`. Snapshot is
  `/ISAPI/Streaming/channels/<id>/picture`. Events come from
  `/ISAPI/Event/notification/alertStream` (multipart, long-lived), and PTZ from
  `/ISAPI/PTZCtrl/channels/<n>/continuous|presets/<p>/goto`. Access-control terminals
  (the gateclerk devices) work as cameras too.
- **Axis VAPIX:** `/axis-cgi/basicdeviceinfo.cgi` (JSON), API discovery
  `/axis-cgi/apidiscovery.cgi`, view areas / multi-sensor (`camera=N` = channel), stream
  profiles `/axis-cgi/streamprofile.cgi`, RTSP
  `/axis-media/media.amp?camera=N&videocodec=h264|h265&resolution=WxH&fps=F`, snapshot
  `/axis-cgi/jpg/image.cgi`, events via the WebSocket `/vapix/ws-data-stream` (where
  the firmware has it) or the RTSP metadata stream (`event=on`, IPCamKit `.metadata`),
  and PTZ `/axis-cgi/com/ptz.cgi`. Reference: Kane610/axis (MIT); its behaviour can be
  ported.
- **HTTP client:** Digest MD5 / SHA-256 / `-sess`, `qop=auth`. Basic **only** over
  TLS. Per-device timeouts.
- **Lockout guard (invariant):** a 401 that answers a *fresh* challenge marks the
  credential bad for that device until the user re-enters it. HTTP, RTSP and event
  reconnects all check the mark first. No path ever sends the same bad credential
  twice. Pinned by FakeCam's lockout counter in tests.
- **RTSP-only devices (measured on the first real site, 2026-12-12):** devices behind
  NAT often expose RTSP (554) but not the HTTP API (ISAPI/VAPIX), sometimes only the
  closed Hikvision SDK port 8000. A device can therefore have `http_port = 0`. Then:
  channels are discovered by an authenticated RTSP DESCRIBE of `<n>01` for
  `n = 1...max_channels`: 404 means an empty slot, and **gaps are normal** (a live NVR
  had channels 1,3,4,5,6,8). Codec and resolution come from the session description /
  first SPS. The snapshot is a decoded keyframe (Phase 2). Events, PTZ and admin
  checks report `unavailable (no HTTP API)` instead of failing. Port 8000 (HCNetSDK) is
  never used. The lockout guard covers RTSP auth exactly like HTTP.
- **Discovery** (`vigil discover`): Hikvision SADP (UDP 37020 multicast probe), Axis
  Bonjour `_axis-video._tcp` (NWBrowser), ONVIF WS-Discovery (UDP 3702). It only lists
  devices; adding one is always explicit.

### 5.2 Streams
- `StreamHub` actor owns one `RTSPClientSession` per (device, channel, profile),
  shared by every view showing it and reference-counted.
- Reconnect: backoff 1 s → 30 s with jitter on network errors, **never on auth
  errors**. Stats per stream: fps, kbps, loss, reconnects, last error.
- Quality pick: a tile under 720 px tall uses the substream, and focus/fullscreen
  uses the main stream. It can be overridden per tile.
- Parameter-set changes (SPS/PPS/VPS from IPCamKit frames) rebuild the format
  description.

### 5.3 Apps' video path
IPCamKit frames → AVCC sample (4-byte length prefix per NALU) → `CMSampleBuffer`
(format description from `CMVideoFormatDescriptionCreateFromH264ParameterSets` /
`...FromHEVCParameterSets`) → `AVSampleBufferDisplayLayer` (a SwiftUI
`NSViewRepresentable`/`UIViewRepresentable`). One serial queue per layer. Decoding is
paused for occluded or minimised windows.

### 5.4 Terminal video (CLI)
- Decode: `VTDecompressionSession` → BGRA `CVPixelBuffer` → vImage scale to the tile's
  exact pixel box. The cell pixel size comes from `TIOCGWINSZ` (falling back to
  `CSI 14 t` / `CSI 16 t`).
- Renderers, auto-detected (`--renderer` overrides):
  1. **kitty graphics** (kitty, Ghostty, WezTerm): replace an image id in place; shared
     memory locally, zlib+base64 chunks otherwise.
  2. **iTerm2 inline images** (`TERM_PROGRAM=iTerm.app`): OSC 1337 with JPEG frames;
     the multipart form for large frames.
  3. **Sixel** (from the DA1 reply; foot, WezTerm, xterm, iTerm2 fallback), quantised
     to 256 colours.
  4. **Half-block** `▀` truecolor, which works everywhere, including tmux and ssh.
  5. ASCII ramp.
- tmux: wrap kitty/iTerm2/sixel in DCS passthrough when `allow-passthrough on`;
  otherwise use half-block and print a one-line hint.
- Frames are dropped, never queued. Default fps is 15 for a single camera and 8 for
  a wall.
- `VigilTUI` handles raw mode, alt screen, resize (SIGWINCH), and keys: `1-9` focus,
  `f` fullscreen tile, `l` layout picker, `t` tour, `s` snapshot, `q` quit. A status
  row shows each tile's name, fps, kbps and an event dot.

### 5.5 Config, layouts, secrets, trust
- macOS: `~/Library/Application Support/vigil/vigil.toml`, shared by the CLI and the
  app (`VIGIL_CONFIG` overrides). iOS: the app container; *call* iCloud Drive sync of
  the config file comes later.
- The config holds sites, devices and layouts, and **never secrets**. A device has
  `credential = "keychain"`. Keychain generic password: service
  `io.github.pom11.vigil`, account `<device-id>`. Headless override:
  `VIGIL_PASSWORD_<ID>` or `--password-stdin`. iCloud Keychain sync is off by default.
- TLS: TOFU. The first connect shows the SHA-256 fingerprint and pins it in config. A
  changed fingerprint is a hard error, and `vigil trust reset <dev>` is explicit. The
  same pin feeds IPCamKit's `TLSOptions(serverTrust: .pinned(...))` for rtsps.
- `vigil doctor` warns on admin-class credentials (recommend Hikvision
  "Operator/User", Axis "Viewer"), Basic auth over HTTP, unpinned TLS, and a missing
  substream.
- Layouts: presets `1, 2, 2x2, 3x3, 4x4, 5x5, 1+5, 1+7, 1+12, 2+8`, or
  `grid = [rows, cols]` with cells `{camera, row, col, rowspan, colspan, profile}`.
  A tour is `{layouts, dwell}`. Each layout lives in its own file,
  `layouts/<name>.toml`, next to `vigil.toml`. The apps rewrite only those files (a
  Codable rewrite drops comments), so hand comments in `vigil.toml` are never
  touched.

### 5.6 App lock
macOS/iOS: optional LocalAuthentication lock (Touch ID / Face ID / password) on
launch and after N idle minutes. iOS blurs the app-switcher snapshot. The CLI relies
on the user session and the Keychain's own lock.

### 5.7 macOS app
A menu bar extra (Radio pattern) lists sites, cameras and layouts. A camera opens a
floating PiP window (always-on-top, aspect-locked, hover controls). A **wall window**
shows one layout per display, with native fullscreen, double-click to focus the main
stream, and number keys. There is a layout editor (drag cameras, resize spans; writes
the TOML), event dots and tile flash, and optional notifications with a snapshot
attachment. Global hotkeys, App Intents / Shortcuts ("Show wall gate"), and a
`vigil://` scheme. Distribution: Developer ID + notarized cask `pom11/tap/vigil-app`
with a Sparkle appcast. The CLI ships as formula `pom11/tap/vigil` (signed +
notarized universal binary).

### 5.8 iOS app
It shares the SwiftUI code. It adds PiP with `AVPictureInPictureController`
(sample-buffer content source), Face ID lock, a widget with the last snapshot
(later), and ad-hoc/TestFlight distribution. Per house rule, development verifies
by compile/link and the simulator; the operator installs on devices.

## 6. Testing and acceptance
- **FakeCam** (`VigilTestKit`): in-process HTTP server (Network.framework
  `NWListener`) emulating ISAPI + VAPIX with Digest, recorded fixtures, a **lockout
  counter** the tests assert stays at ≤ 1 failure, and an alertStream/event generator.
- **RTSP test source:** `scripts/teststream.sh` publishes `testsrc2` H.264 and H.265
  (1080p main + 640x360 sub) through mediamtx in a throwaway container locally (on
  the macOS runner in CI). Reconnect tests kill and restart it.
- Golden tests: renderer escape output for fixed frames, layout geometry, layout
  TOML round-trip.
- Fuzz-style property tests: ISAPI XML, VAPIX JSON, Digest challenge parser, layout
  TOML.
- **Acceptance = real devices** (one Hikvision camera, one Hikvision NVR channel, one
  Axis camera on a lab network): `scripts/acceptance.sh` runs probe, snapshot, a 30 s
  watch at ≥ 10 fps, a 4-tile wall, an event round-trip, and the lockout check (a
  wrong password must show exactly one failed login in the device log). Mocks never
  count as acceptance.
- Public-repo hygiene gate in CI: only TEST-NET addresses (192.0.2.0/24,
  198.51.100.0/24, 203.0.113.0/24) in tracked files, no secrets, no private names,
  no generated-by trailers.

## 7. Releases
SemVer. CLI tags `vX.Y.Z` (formula), app tags `app-vX.Y.Z` (cask + appcast, iOS
ad-hoc IPA). `v0.x` until both vendors pass acceptance on CLI + macOS.

## 8. Left to the builder
Library minor versions; file splits inside each target; exact TOML key names beyond
those above; the app's visual design (it follows the Radio look); the half-block
dithering method.
