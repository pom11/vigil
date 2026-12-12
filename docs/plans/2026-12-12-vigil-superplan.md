# vigil superplan

**Goal:** ship the `vigil` CLI, the macOS app and the iOS app for Hikvision + Axis
cameras, in that order, each gated by real-device acceptance.

**Spec:** `docs/design/2026-12-12-vigil-design.md` · research:
`docs/research/2026-12-12-landscape.md`

**How work runs:** each task in a phase plan is one card on the `vigil` board. A
card ships one DRAFT PR. The reviewer reviews every PR and merges by squash.
`main` is protected: the CI `build-test` and `hygiene` checks are required. Phase
plans are written just before their phase starts, so later phases build on what
the earlier ones actually shipped.

## Phases and gates

| # | Phase | Ships | Gate to start the next phase |
|---|---|---|---|
| 0 | Foundation | package skeleton, CI + hygiene gate, FakeCam, RTSP test source | CI green on `main`; FakeCam Digest + lockout counter tested |
| 1 | Device brain + CLI basics | config/layout model, Keychain, Digest, HTTP client with lockout guard + TLS TOFU, Hikvision ISAPI + Axis VAPIX drivers, `vigil device add/ls/rm/probe`, `snap -o`, `doctor`, `discover` | probe + snapshot pass on real Hikvision camera, Hikvision NVR channel, Axis camera; lockout check passes (one failed login per bad password) |
| 2 | Streams + terminal video | `StreamHub` on IPCamKit (shared sessions, reconnect, stats, quality pick), VideoToolbox decode, renderers (kitty, iTerm2, sixel, half-block, ascii) + detection + tmux passthrough, `vigil watch`, `vigil wall`, `vigil clip`, `snap --show` → **CLI v0.1** (signed formula) | 30 s watch at ≥ 10 fps in iTerm2, Ghostty, kitty, WezTerm and tmux; 2x2 mixed-vendor wall; acceptance script green |
| 3 | Events, PTZ, tours | ISAPI alertStream, VAPIX WebSocket events + RTSP metadata, `vigil events --follow --json`, tile event dots, opt-in `vigil ptz`, tours, `vigil import gateclerk` → **CLI v0.2** | event round-trip on both vendors on real devices |
| 4 | macOS app | xcodegen app on the same targets; menu bar extra, wall window per display, PiP windows, layout editor, Touch ID lock, hotkeys, App Intents, event notifications; notarized cask + Sparkle → **app v0.1** | 16-tile wall < 15 % CPU on Apple silicon; same layout opens in CLI and app; operator acceptance on their Mac |
| 5 | iOS app | shared SwiftUI, sample-buffer PiP, Face ID lock, ad-hoc IPA → **app v0.2** | simulator + operator device acceptance |
| 6 | Later | ONVIF fallback (SOAP device/media/PTZ), recordings (ONVIF replay via IPCamKit, ISAPI search), Axis signed-video verification, snapshot widget, iCloud config sync; Android / Windows re-planned only after this | — |

## Integration steps (fleet)

1. **Done 12-12:** hscc project `vigil` (repo `pom11/vigil`, public; board `vigil`;
   profile `vigil-orch`; registry entry).
2. Branch protection on `main` (required checks `build-test`, `hygiene`) as soon as
   the Phase 0 CI lands.
3. `vigil-orch` runs the board: it cuts one card per plan task, keeps cards atomic,
   and reports to the reviewer. The operator opens its pane; nothing is created in
   session 0 without them.
4. The orchpad chain on general's pad tracks each phase as a parent item with one
   subtask per open card.
5. IPCamKit is pinned to an exact version and mirrored as the fork `pom11/IPCamKit`
   (sync on each pin bump). Upstream fixes go upstream first.
6. **Lab devices (operator):** network access from this Mac to one Hikvision camera,
   one Hikvision NVR with ≥ 2 channels, and one Axis camera, each with a
   live-view-only user. The operator stores the passwords with
   `vigil device add … --password-stdin` or in Keychain Access, never in chat or cards.
   Phase 1 acceptance waits on this.
7. Releases follow the house pattern: Developer ID signing + notarization from this
   Mac, the formula `vigil` and the cask `vigil-app` in `pom11/tap`. The team id and
   signing identities stay in a local env file, never in the repo.
8. gateclerk bridge (Phase 3): `vigil import gateclerk <sites.toml>` adds terminals as
   cameras and copies host, port and keychain references only.

## Global rules for every card
- Public repo: TEST-NET addresses only (192.0.2.0/24, 198.51.100.0/24,
  203.0.113.0/24), no real hosts, names, secrets, team ids, or generated-by trailers.
- Read-only toward devices. The only write is PTZ, and only behind `--allow-ptz`.
- The lockout guard is an invariant: no code path re-sends a credential that a fresh
  challenge rejected.
- Tests run offline against FakeCam / the test stream. Real-device acceptance is a
  separate, operator-run step and is the only acceptance that counts.
