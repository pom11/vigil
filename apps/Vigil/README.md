# VigilMac — the vigil macOS app

Generated project, never hand-edited:

```sh
xcodegen generate --spec apps/Vigil/project.yml   # writes Vigil.xcodeproj (gitignored)
```

## Build

```sh
xcodebuild build -project apps/Vigil/Vigil.xcodeproj -scheme VigilMac \
  -destination 'generic/platform=macOS' -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO
```

## Test

`VigilMacTests` is a **hosted** unit-test target — it runs inside
`VigilMac.app`'s process (that hosting is what makes the Keychain gate
honest: a `SecItem` call there is charged to the app binary's identity).

```sh
xcodebuild test -project apps/Vigil/Vigil.xcodeproj -scheme VigilMac \
  -destination 'platform=macOS' -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO
```

Headless only. Never launch a built bundle via `open`, and never install
one — the repo rule for every app card.

## The Keychain gate (`AppKeychainGateTests`)

The 2.3 acceptance gate from the 2.0b spike
(`docs/spikes/2026-12-14-keychain-sandbox.md`): the app must be able to
store and read back **its own** Keychain item under a **real** signing
identity. It is opt-in — CI has no identity, so CI skips it — and it
touches only its own synthetic item
(service `io.github.pom11.vigil.mac.selftest`, account `selftest-1`, random
value per run, deleted and proven absent). It never reads the CLI's items,
and it never changes the default keychain or the keychain search list.

To run it on a machine with an Apple development identity:

```sh
cd apps/Vigil
xcodegen generate --spec project.yml
touch ~/.vigil-app-keychain-gate          # the on-switch (or set
                                          # VIGIL_APP_KEYCHAIN_TESTS=1 in an
                                          # Xcode TestAction you build by hand)
xcodebuild test -project Vigil.xcodeproj -scheme VigilMac \
  -destination 'platform=macOS' -derivedDataPath build/DerivedData \
  -only-testing:VigilMacTests/AppKeychainGateTests \
  CODE_SIGN_IDENTITY="Apple Development" DEVELOPMENT_TEAM=<your-team-id> \
  CODE_SIGN_STYLE=Automatic
rm ~/.vigil-app-keychain-gate             # back to skip for plain runs
```

The marker file, not a shell variable, is the on-switch because a macOS
hosted test provably inherits neither the invoking shell's environment nor
extra argv (measured on Xcode 27.2).

## What 2.3 is, and is not

* **Read-only.** The sidebar answers `vigil device ls`'s question from the
  same reader (`VigilConfig.load`). No add/edit/delete, no stream starts.
* **Import flow (2.0b option C).** The view model takes an explicit
  `SecretStore` and never calls it in 2.3; no password is displayed or
  requested. 2.4 wires the real import path.

## What 2.4b adds (and what it still is not)

The detail pane gained a live tile: `LiveTileView` (chip word, Watch/Stop,
the import dialog) over `TileSurfaceView` (an `MTKView` host presenting a
clear pass — the 2.5 pixel path attaches at
`TileSurfacePresenter.present(clearedSurfaceIn:)`). `TileRuntime`, built
at the entry point, hands each device one `TileViewModel` wired to
`UnwiredTileStreaming` + `WaitingDecodeConsumer`: until `Package.swift`
exports `VigilStream`/`VigilDecode` to this target, those two sentences
are the honest on-screen truth, not a spinner pretending otherwise.
Watch stays disabled without a saved import (write-first, on screen and
in `begin()`).
