# vigil — landscape research (2026-12-12)

Method: GitHub search and repo API reads (stars, last push, licence, README, source
tree), plus web searches for the vendor SDK and documentation status. Numbers are
GitHub stars and last-push dates as of 2026-12-12.

## 1. Is there already an open-source viewer like this?

No open-source project combines **native desktop/terminal live view** with **vendor
device APIs** (ISAPI/VAPIX) for both Hikvision and Axis.

| Project | ★ | Lang / licence | What it is | Gap vs vigil |
|---|---|---|---|---|
| iEvgeny/cctv-viewer | 194 | C++ Qt, GPL-3 | FFmpeg multi-stream viewer, merged cells, presets, carousel | URL-only (no device API), Linux-first (snap/PPA) |
| e1z0/QAnotherRTSP | 18 | Go + Qt + FFmpeg, GPL-3 | tray app, borderless snapping windows, VideoToolbox, stats overlay | URL-only, no grid wall, no events, GPL |
| opnvr/viewer | 12 | JS, MIT | browser RTSP grid 2x2/3x3 | web, needs a server |
| zijiewan489-a11y/rtsp-viewer | 4 | Swift, MIT | small macOS RTSP viewer | toy |
| Vando-sketch/CamGrid | 4 | Kotlin | camera wall for Android/TV/desktop/iOS on top of go2rtc | needs go2rtc server |
| camera.ui | 1.2k | TS, custom licence | full local NVR platform + desktop/mobile/TV clients | server product, some paid features |
| Frigate / Viseron / Scrypted / ZoneMinder / Shinobi / kerberos agent | 38k / 3.8k / 6k / 6k / — / 1.1k | various | NVRs (record + detect) | servers, not viewers |

Commercial macOS: **ViewCam** (Ben Software, the SecuritySpy authors; ONVIF, group
windows), **uViewer for Axis** (paid, Axis-only, 1/4/8/9 layouts). Neither is open
source, and neither has a terminal side.

**Conclusion:** the gap is real. vigil should *interoperate* with the servers rather
than compete with them: go2rtc, Frigate and mediamtx restreams are just RTSP/WebRTC
sources.

## 2. Vendor SDKs and documentation

- **Hikvision HCNetSDK (Device Network SDK):** closed binaries for Windows and Linux
  only. There is no macOS desktop build and no ARM in the third-party wrappers, and it
  is under the Hikvision Materials License Agreement. **Unusable** for an open-source
  macOS/iOS/Android app. Community wrappers (Go, Java, Python) only wrap the
  Windows/Linux `.so`/`.dll`.
- **Hikvision ISAPI docs:** sit behind the partner portal (tpp.hikvision.com), which
  requires signing the MLA. Practical sources are the open-source clients below, our
  own gateclerk ISAPI transport, and the community guide uchkunr/hikvision-best-practices
  (CC-BY-4.0; covers Digest auth).
- **Axis VAPIX:** public docs at developer.axis.com. They cover event streaming over
  WebSocket (`/vapix/ws-data-stream`), event and metadata streams over RTSP (ONVIF XML),
  media stream over HTTP, and stream profiles. Official open-source pieces from Axis:
  `media-stream-library-js` (314★, browser RTSP-over-WebSocket player), and
  `signed-video-framework` (Axis signed video: we could **verify footage authenticity**,
  a differentiator). ACAP SDKs run *on* the camera and are not relevant for a client.
- **ONVIF:** official specs are on GitHub (onvif/specs). Both vendors implement
  Profile S/T, so ONVIF is the generic fallback (discovery, stream URIs, PTZ, events).
  On Hikvision it is often off by default and needs a separate ONVIF user.

## 3. Best protocol references we can reuse or learn from

| Repo | ★ | Licence | Use |
|---|---|---|---|
| Kane610/axis | 41 | MIT | Home Assistant's Axis library + CLI: api discovery, basic device info, stream profiles, view areas, PTZ, events/metadata stream, MQTT, params. **Best VAPIX reference; MIT, so code can be ported** |
| maciej-or/hikvision_next | 230 | **no licence** | Home Assistant ISAPI for NVRs + cameras (channels, events, notifications). Read as a reference only; do not copy |
| mezz64/pyHik | 211 | MIT | Hikvision alertStream event parsing |
| MissiaL/hikvision-client | 263 | MIT | ISAPI client |
| pom11/gateclerk (ours) | — | MIT | ISAPI transport, Digest, keychain credentials, doctor, read-only discipline |
| loozhengyuan/hikvision-sdk | 157 | GPL-3 | Go ISAPI (stale since 2022, GPL) |
| trunnion/vapix | 10 | none | Rust VAPIX (stale since 2021) |
| FantasticFiasco/axis-js | 21 | Apache-2 | TS VAPIX packages |
| use-go/onvif 504 (Go, MIT, stale 2024) · lumeohq/onvif-rs 143 (Rust, MIT) · agsh/onvif 799 (TS, MIT) · python-onvif-zeep 545 | | | ONVIF clients |

## 4. Media: RTSP, decode, players

- **AVFoundation cannot play RTSP.** Apple apps need FFmpeg/libmpv/VLC or their own
  RTSP depacketizer feeding `AVSampleBufferDisplayLayer`.
- **libmpv is available on every target:** MPVKit (LGPL build, iOS/macOS/tvOS),
  mpv-android (3.8k★, MIT app over libmpv), and libmpv on Windows/Linux. It uses
  hardware decode (VideoToolbox / MediaCodec / D3D11 / VAAPI) and handles RTSP via
  FFmpeg. LGPL with dynamic linking is compatible with an MIT app.
- Flutter wrappers: **media_kit** (libmpv on all 5 platforms; last pub release
  2025-12-13, 383 open issues: slowing down), **fvp** (libmdk, active, but the
  mdk-sdk licence needs checking).
- RTSP libraries if we ever need our own: **gortsplib** (Go, MIT, mediamtx's client),
  **go2rtc** (Go, MIT, 14.9k★; importable `pkg/` with rtsp, onvif, isapi (two-way audio),
  h264/h265, mp4, ascii), **retina** (Rust, Apache-2, from Moonfire NVR), live555
  (LGPL), ZLMediaKit.
- go2rtc's own notes: Hikvision uses "a lot of proprietary streaming technologies".
  Low-latency playback tips: `ffplay -fflags nobuffer -flags low_delay`.

## 5. Terminal video — already solved for a single stream

- **mpv** has terminal outputs: `--vo=kitty` (mpv ≥ 0.36; kitty/WezTerm/Ghostty,
  optional shared memory), `--vo=sixel` (libsixel), and `--vo=tct` (truecolor blocks,
  works everywhere). **Kitty and sixel take `--vo-*-left/top/cols/rows`**, so N mpv
  processes can each draw one tile of a wall. `--vo-kitty-auto-multiplexer-passthrough`
  handles tmux, and mpv's JSON IPC gives control and stats.
- **timg** (2.8k★, GPL-2) plays video in sixel/kitty/iTerm2. **chafa** (5.5k★, LGPL
  library) renders frames to any terminal format. **viu**/**ratatui-image** (Rust)
  handle images. **tplay** (Rust) is an ASCII player.

**Conclusion:** vigil should not write a terminal video renderer. Terminal walls =
our TUI chrome (labels, status, keys, layout) + one mpv per tile at a fixed cell
rectangle. iTerm2 has no mpv vo (kitty protocol is not supported there), so it falls
back to `tct` blocks or `timg`/`chafa` frames.

## 5b. SDK sweep (second pass, 19:0x)

**Official vendor SDKs: none usable for an open-source macOS/CLI app**

| SDK | Platforms | Status | Verdict |
|---|---|---|---|
| Hikvision Device Network SDK (HCNetSDK) + PlayM4 decoder | Windows, Linux x64 only (V6.1.11.40, 2026-10) | closed binaries, Materials License Agreement | no macOS/iOS; cannot ship in an OSS repo |
| Hikvision Web SDK | browser (B/S) | closed, partner portal | not for native apps |
| EZVIZ Open SDK (Hikvision's consumer cloud) | iOS (Swift, MIT wrapper, 2026-11), Android (Apache), web | **cloud**: needs an EZVIZ AppKey and devices bound to the cloud account | against local-first; possible *optional* remote adapter much later |
| Hik-Connect | no public SDK (unofficial Python: cristianojmiranda/hikcloudstream) | — | no |
| AXIS Media Control SDK (ActiveX, Windows) | Windows | **discontinued 2026-09-24** (EU CRA), support ends 2029 | no |
| AXIS Media Parser SDK | Windows | **discontinued** (4.31) | no |
| Axis open-source: media-stream-library-js, signed-video-framework | browser/Node; C library | active, MIT/Apache | the signed-video library is a later feature (authenticity check) |
| Axis ACAP Native / CV SDK | runs ON the camera | active | not a client SDK |
| Milestone MIP SDK, Genetec SDK | for their VMS servers | commercial | not relevant |

**Open-source "SDK-grade" libraries per platform**

| Platform | Live video | Notes |
|---|---|---|
| macOS / iOS | **steelbrain/IPCamKit** (Swift, MIT, 2026-11) | pure Swift, no deps, Swift 6 concurrency. H.264/H.265 NALUs straight to VideoToolbox; Digest MD5/SHA-256 (+sess); RTSP over TCP/UDP/multicast/HTTP/WebSocket; **rtsps with pinned SHA-256 fingerprint**; ONVIF metadata; **ONVIF replay** (recordings, seek, reverse); two-way audio. Tested with Hikvision. Needs Swift 6.4 / Xcode 27. One maintainer (also wrote LemurCam, a shipping macOS app on it). Alternatives: MPVKit (LGPL), VLCKit (LGPL), KSPlayer (GPL, no) |
| Android | **androidx Media3 ExoPlayer RTSP** (official, Apache-2) | H.264/H.265, TCP fallback; alt alexeyvasilyev/rtsp-client-android (452★, Apache, MediaCodec), mpv-android/libmpv |
| Windows / Linux | libmpv or FFmpeg (LGPL), GStreamer | no native OS RTSP stack |
| Terminal | mpv `--vo=kitty/sixel/tct` with tile positioning | see §5 |
| Any (if we own RTSP) | gortsplib / go2rtc pkg (Go), retina (Rust), IPCamKit (Swift), live555 (C++) | |

**ONVIF SDKs:** sr99622/libonvif (pure Python, 334★) and its onvif-tui (a camera TUI
for discovery, PTZ and events, but no video); Cayenue (Apache-2, Python/Qt, ONVIF
viewer + NVR for Linux/Mac/Windows, 38★); lumeohq/onvif-rs (Rust); agsh/onvif (TS);
use-go/onvif (Go, stale). No maintained Swift ONVIF library (rvi/ONVIFCamera is
stale since 2020). IPCamKit covers the ONVIF *streaming* parts (metadata, replay,
backchannel) but not the SOAP device/PTZ services.

**Full VMS clients that are open source:** networkoptix/nx_open (MPL-2.0, C++/Qt).
It is the Nx Witness Desktop Client (Windows/Linux/macOS), but it talks to the closed
Nx server, not to cameras. Useful as a UI/layout reference only.

## 6. What this changes

1. The project's own code is the **device brain**: ISAPI/VAPIX/ONVIF clients,
   discovery, credentials and lockout guard, TLS pinning, events, PTZ, layouts and
   config. It is **not** a media stack. **mpv/libmpv is the player on every surface.**
2. That removes the main reason I picked Go (gortsplib for RTSP). The language should
   be chosen by how the core reaches five platforms and who writes it.
3. A lockout caveat moves to the player supervisor: mpv/FFmpeg must not be restarted
   in a loop on an RTSP 401.

## 7. Stack options after research

| | A. Rust core + native shells | B. Swift-first | C. Flutter everywhere |
|---|---|---|---|
| Core | one Rust crate set (HTTP/XML/JSON, keyring, layouts) | Swift package | Dart package |
| CLI | Rust (`clap` + `ratatui`), mpv tiles | Swift (argument-parser), mpv tiles | Dart `compile exe`, mpv tiles |
| macOS / iOS | SwiftUI + MPVKit, core via UniFFI | SwiftUI + **IPCamKit → VideoToolbox** (no mpv, no FFmpeg in the app), core native | Flutter + media_kit |
| Android | Compose + libmpv, core via UniFFI (Kotlin) | core ported to Kotlin, Media3 ExoPlayer RTSP | same Flutter app |
| Windows/Linux | WinUI/C# (uniffi-bindgen-cs) or Rust UI + libmpv | weak (Swift on Windows) | same Flutter app |
| Core written | once | once for Apple + a port per other platform | once |
| macOS feel | native (Radio-grade) | native (Radio-grade), fastest to ship | good, not native; multi-window and menu-bar weak |
| Who builds it | our build fleet is new to Rust | our fleet has shipped Swift (hscc apps, Radio) | our fleet ships Flutter apps regularly |
| Risk | Rust learning curve | second core later | media_kit maintenance slowing; macOS priority compromised |
