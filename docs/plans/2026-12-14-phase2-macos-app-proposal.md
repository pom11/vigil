# Phase 2 — macOS app: card-cut plan (approved 2026-12-14; first wave: 2.0, 2.0b, 2.1, 2.2)

Date 2026-12-14. Author: vigil-orch. **APPROVED by the reviewer 2026-12-14
19:3x with three amendments — this revision carries them.** First wave after
this doc merges: 2.0, 2.0b, 2.1, 2.2 (2.1/2.2 in parallel). No cards exist
until then.

## 1. Re-sequence note (ACCEPTED 2026-12-14 — operator focus: CLI -> macOS -> iOS)

The superplan places the macOS app at **phase 4**, after streams/terminal
video (2) and events/PTZ/tours (3). The 2026-12-14 direction is to build the
**app next**, labelled Phase 2, after Phase 1 (CLI device brain) closes.
Consequences this proposal bakes in — each is a reviewable choice:

- The app needs live video, so the **shared stream core is pulled forward**:
  `VigilStream` session supervisor + `VigilDecode` (VideoToolbox). These were
  old-phase-2 items 1-2; everything else of old phase 2 (terminal renderers,
  `watch`/`wall`/`clip`, detection, tmux) stays deferred.
- **Events-dependent app features stay deferred**: event dots, tile flash,
  notifications with snapshot attachments (design 5.7) need the old-phase-3
  events layer (`events()` on DeviceDriver). Not carded here.
- The superplan gate "same layout opens in CLI and app" has no CLI `wall`
  yet. **Accepted** gate amendment (reviewer, 12-14 19:3x): **the layout TOML
  round-trips** — the app
  writes a layout, the CLI reads it (`device ls`/`snap` resolve against it),
  golden-tested both ways. The render-equality half moves to whenever CLI
  wall ships.
- Old phases 2/3 renumber to 3/4 afterwards; the superplan table gets a
  amendment line, not a rewrite.

## 2. Facts at cut time

- main `8b9d660` (Phase 1 CLI + the discover security fix merged).
- Package targets already exist as the design's skeleton: `VigilCore`,
  `VigilHikvision`, `VigilAxis`, `VigilStream` (IPCamKit, probe today),
  `VigilDecode` / `VigilTerm` / `VigilTUI` (empty), `vigil` CLI,
  `VigilTestKit` (FakeCam). 251 tests, hygiene + build-test CI.
- No `apps/` directory yet; no project.yml.
- Binding laws carry over unchanged: TEST-NET-only examples, masking,
  read-only toward devices, lockout-guard invariant, **nothing built is
  ever installed on this Mac** (compile/CI artifacts only), and a **locally
  launched build runs only ever against the local RTSP test source**, no
  co-author or
  generated-by trailers. **macOS has no simulator** (12-14 19:3x): every
  acceptance is headless — XCTest / a UI-test target run in CI, or a unit
  test over the view model.

## 3. Card slices (one deliverable each, `ios-engineer`, PR-per-card, squash)

Worker/merge protocol per card: worker opens DRAFT PR from current main,
orchestrator battery, reviewer merges. HANDOFF text identical to Phase 1.

| # | Card | Touches | Depends | Acceptance (one sentence) |
|---|------|---------|---------|---------------------------|
| 2.0 | xcodegen scaffold: `apps/Vigil/project.yml` + minimal SwiftUI app target `VigilMac`, links VigilCore; CI job builds it with `xcodegen` + `xcodebuild build` (no install, no signing identity) | apps/, .github | — | CI app-build job green; `swift build` unaffected |
| 2.0b | **SPIKE (before 2.3):** can a sandboxed `VigilMac` read the CLI's Keychain items (service `io.github.pom11.vigil`, account = device id)? Test-only against a **scratch keychain or a test service name — never the operator's real items.** Deliverable is a findings note: the outcome options (app-group / non-sandbox / import flow) + a recommendation | spike, notes only | 2.0 | findings note merged with a recommendation; no code, no app change, no real Keychain item touched |
| 2.1 | StreamHub supervisor v1 in VigilStream: one session per device+profile, `AsyncStream<Sample>`, start/stop refcount, reconnect with backoff, stats; credentials via SecretStore, **guard parity: never resend a refused credential** | Sources/VigilStream | — | unit tests on FakeRTSP source cover share/reconnect/stop-all; lockout-parity test green |
| 2.2 | VigilDecode: VTDecompressionSession H.264 → `CVPixelBuffer`, format-desc from SDP sprop, vImage scale helper | Sources/VigilDecode | — | decode of the 0.4 RTSP test source frames in a unit test, non-empty buffers |
| 2.3 | App shell: WindowGroup, sidebar = `device ls` data from VigilCore, read-only, no streams | apps/Vigil | 2.0, 2.0b | app target builds; unit test renders device list from a temp config |
| 2.4 | One live tile: sample-buffer view (MTKView) fed by StreamHub+Decode, substream default, stop-on-close | apps/Vigil | 2.1, 2.2, 2.3 | headless: CI test drives the tile view model against the local RTSP test source frames; buffers received, stop releases sessions |
| 2.5 | Wall grid v1: one window, preset layouts only (`1x1..5x5`, parsed from the CLI layout model), tile pool caps concurrent streams at a configurable N | apps/Vigil | 2.4 | 2x2 of the local test source decodes with exactly 2 sessions (shared-profile rule visible in stats) |
| 2.6 | Layout bridge tests: same `layouts/<name>.toml` read by CLI types and by the app; golden files both directions | Tests | 1.x, 2.5 | golden round-trip test green; app never re-implements TOML parsing |
| 2.7 | Layout editor v1: drag cameras into cells, resize spans, save writes **only** `layouts/*.toml` (Codable rewrite, comment-loss documented in-app) | apps/Vigil | 2.5, 2.6 | edit-and-save round-trips through the CLI reader unchanged |
| 2.8 | Menu bar extra (Radio pattern): cameras + layouts, opens windows | apps/Vigil | 2.3 | builds; menu actions are command objects unit-testable without UI |
| 2.9 | PiP floating window: always-on-top, aspect-locked, hover controls | apps/Vigil | 2.4 | headless: window-config view model unit-tested (level, aspect lock, hover state machine); UI-test target in CI if the level API proves unit-unreachable |
| 2.10 | Wall window per display + native fullscreen + double-click focus + number-key switch | apps/Vigil | 2.5, 2.8 | multi-display logic unit-tested against a fake display enumeration |
| 2.11 | App lock: LocalAuthentication, optional, launch + idle N minutes | apps/Vigil | 2.3 | lock state machine unit-tested; `.authorized` never bypasses the Keychain |
| 2.12 | Global hotkeys + `vigil://` scheme (open camera/layout) | apps/Vigil | 2.10, 2.8 | URL parsing table-tested; no event taps without entitlement declared |
| 2.13 | App Intents ("Show wall <layout>") | apps/Vigil | 2.10 | intent intents-registered, parameterized by layout name, unit-tested |
| 2.14 | Notarized-build **script only**: export archive, `notarytool` invocation gated behind explicit operator run; nothing installed | scripts/ | 2.13 | script shellcheck-clean + dry-run mode tested; CI never runs the live path |
| 2.15 | Developer ID + cask + Sparkle appcast — **operator-owned card** (LIVE surface: signing identities, public tap) | infra | 2.14 | never dispatched to a worker; blocked by design until 1.13 closes |
| 2.G | Phase 2 gate: operator acceptance on their Mac — 16-tile wall < 15 % CPU (substreams), layout round-trip (accepted gate amendment, §1) | docs/acceptance.md | 2.13 | operator-run only; runbook-style doc authored before dispatch, as 1.13 |

**First wave after this doc merges (reviewer, 12-14 19:3x): 2.0, 2.0b, 2.1,
2.2 — 2.1/2.2 in parallel.** Then cut wave by wave via the usual CLI route,
parents as listed, one at a time per area. Same flow throughout: worker
opens DRAFT PR from current main, orchestrator battery, reviewer merges.

## 4. Explicitly NOT carded here

- Terminal renderers, `vigil watch` / `wall` / `clip`, detection, tmux
  (old phase 2 remainder) — next phase after this one, or sooner if the
  reviewer re-prioritizes.
- Events (`events()` on the drivers), PTZ, tours, event dots / notifications.
- iOS target (`VigiliOS`) — stays at its own phase; 2.0's scaffold keeps the
  App/Sources layout SwiftUI-multiplatform-ready so it costs nothing later.
- Recording, ONVIF, iCloud sync (phase 6).

## 5. Risks the reviewer should price in

1. **App-phase gates are operator-Mac gates.** Like 1.13, most "pass"
   judgments here are real-device/real-Mac acceptance, so expect another
   runbook + blocked-for-operator card (2.G).
2. **16-tile < 15 % CPU is a performance budget** — 2.5's tile-pool +
   substream default is where it is won or lost; do not accept a full
   Quality 2.5 without a measured number on the local test source.
3. **SecretStore from an app sandbox** — `SecItem` access groups behave
   differently under sandbox+entitlements, and the sandboxed app may not
   read the CLI's Keychain items (same service, account = id). **Not a
   surprise: carded as spike 2.0b, before 2.3** — test-only against a
   scratch keychain or a test service name, never the operator's real
   items; outcome options (app-group / non-sandbox / import flow) plus a
   recommendation, decided before any UI card touches secrets.
