# Spike 2.0b — sandboxed VigilMac vs the CLI's Keychain items

**Question:** can a sandboxed macOS app read the Keychain items the vigil CLI
writes (`KeychainSecretStore`: generic password, service
`io.github.pom11.vigil`, account = device id)?

**Short answer: no.** Measured on macOS 27.2 with synthetic stand-ins: a
sandboxed app does not even *see* the CLI's items (`SecItemCopyMatching` →
`-25300 errSecItemNotFound`, no prompt), and without a valid signing identity
it cannot write any Keychain item at all (`SecItemAdd` → `-60005`,
"The authorization was denied"). The two sharing mechanisms that could work —
a shared `keychain-access-groups` group, or dropping the sandbox — both
require a real, trusted code-signing identity; neither is free.
**Recommendation below: import-flow (option C) for 2.3.**

## What was set up (all synthetic, nothing installed)

Harness under a scratch dir only; the vigil repo and the real Keychain
content are untouched. Test items used the **synthetic service**
`io.github.pom11.vigil-spike` with account `dev-test-1` inside a
**throwaway keychain** (`security create-keychain` in the scratch dir); the
user default keychain + search list were redirected to it only for the
duration of each script run and restored + verified afterwards. All
`security` calls that can raise a GUI prompt were wrapped in a killable
timeout.

A single Swift tool replicates `KeychainSecretStore`'s exact item shape
(generic password, service + account keys, `kSecAttrSynchronizable=false`,
no data-protection-keychain flag). Identities under test:

| binary | signing | entitlements |
|---|---|---|
| `spikecli` / `spikecli2` | ad-hoc, distinct cdhashes | none (vigil-CLI stand-ins) |
| `SpikeV1.app` | ad-hoc | sandbox |
| `SpikeV2.app` | ad-hoc | sandbox + application-groups + keychain-access-groups |
| `SpikeV3.app` + `spikecli3` | attempted self-signed identity | as V2 / group member |

Apps were launched through LaunchServices (`open -W`). Note: a
sandbox-entitled binary **exec'd directly from a shell is not sandboxed**
(result file landed in `/var/folders`, not the container) — all sandbox
conclusions below come from LaunchServices launches, where the profile
demonstrably engaged: the result file resolved under
`~/Library/Containers/<bundle-id>/Data`, and the Keychain denials differ
from any unsandboxed identity's behavior. One disclosure: even under the
LaunchServices launch, a **home-root file write still succeeded**
(`~/vigil-spike-home-probe.txt`, removed after writing) — a macOS 27
sandbox detail this spike did not chase; it does not bear on the Keychain
conclusions, which are securityd-side, not file-side.

## Observations (rounds 1–2, the authoritative matrix)

| # | requester | sandbox | operation | result |
|---|---|---|---|---|
| 1 | `spikecli` (creator) | no | add, then get own item | `rc=0` both — CLI self-use is silent, as today |
| 2 | `spikecli2` (different ad-hoc identity) | no | get the CLI's item | **blocked on a SecurityAgent prompt** (>20 s, killed) |
| 3 | `/usr/bin/security find-generic-password -g` | no | get the CLI's item | **blocked on prompt** (fresh keychain's partition list rejects silent `apple-tool` access) |
| 4 | `SpikeV1` | **yes** | get the CLI's item | **`rc=-25300` `errSecItemNotFound`, immediate, no prompt** |
| 5 | `SpikeV1` | yes | add its own item | **`rc=-60005`** — "The authorization was denied"; the following get is `-25300` |
| 6 | `SpikeV2` | yes, + group entitlements | anything | **never launches**: `open` → launchd `POSIX 163 "Launchd job spawn failed"`; direct exec → `SIGKILL`. Kernel: *"Code has restricted entitlements, but the validation of its code signature failed. Unsatisfied Entitlements:"* |

`securityd`'s `kcacl` log line for case 2 makes the mechanism explicit: the
generic-password item's ACL is
`ThresholdAclSubject(1 of 2)[ CodeSignatureAclSubject(cdhash-of-creator) ,
KeychainPromptAclSubject(desc: <service>) ]` — i.e. either the creating
binary's cdhash, **or an operator clicking the Allow/Always-Allow dialog**.
The prompt is not an artifact; it is the ACL.

Two facts stand out for the 2.x design:

- The sandboxed failure is **silent** (`ItemNotFound`), not a prompt — a
  sandboxed VigilMac would report "password not stored" for devices whose
  passwords the CLI already has. Silent wrongness, worst class.
- Non-sandboxing alone does **not** buy silent reads either — case 2 is
  exactly that: a plain cross-identity CLI read hangs on the dialog.

## Attempted positive control (round 3) — and why it terminates

To prove the shared-group mechanism end to end without touching any real
identity, I built a fully synthetic one: self-signed cert (`CN=VIGILSPIKEID`)
imported into the throwaway keychain with a codesign-only ACL. Results:

- `security import` of the `.p12`: succeeds (`1 identity imported`).
- `security add-trusted-cert -r trustRoot -p codeSign`: **hangs indefinitely**
  — an authorization dialog, which no headless session can approve.
- Consequence: `security find-identity -v` counts it 0, and `codesign`
  refuses it outright (`VIGILSPIKEID: no identity found`).

So the group-sharing positive path is **not testable headless** on this
machine: any identity codesign will use must be *trusted*, and making a
synthetic identity trusted is an interactive act; an Apple-issued identity is
trusted by default. Group sharing between two binaries sharing one
team-prefixed `keychain-access-groups` group is standard documented macOS
behavior — but flag it as the one leg of this spike that rests on
Apple's word, not on a measurement here.

(The round-3 matrix rows after the failed signing are artifacts of an
unsigned `SpikeV3` and were discarded.)

## Outcome options for 2.3 / 2.4

**A. Shared keychain group (`keychain-access-groups` + app groups).**
CLI and app both signed with one trusted Apple-issued identity, both
carrying the entitlements; the CLI stores items with `kSecAttrAccessGroup`
set to the shared group.
*Cost:* the identity is the whole bill — case 6 proves no ad-hoc/self-signed
path exists at all. The Homebrew CLI would have to ship signed by the same
team identity as the app (cert in CI, notarization, supply-chain surface).
Existing items are groupless and must be re-entered once after a migration;
the groupless legacy items of opted-out users remain app-invisible. Only
silent path once shipped.

**B. Ship VigilMac unsandboxed (hardened runtime only).**
*Cost:* measured above (case 2) this still gates on the per-item ACL prompt —
the operator clicks Allow/Always-Allow per device item, and "Always Allow"
binds to the app's cdhash/path, so app rebuilds can re-prompt. It also drops
the sandbox entirely for a security product, and forfeits the Mac App Store.
Buys strictly less than A for strictly more loss.

**C. Import flow — the app owns its own items.**
VigilMac stores its own generic-password items (own default access group);
a one-time import puts secrets in (operator re-enters in the app's device
form, or a future `vigil export` one-shot the app consumes and zeroes).
*Cost:* two stores can drift — a password rotated via CLI needs re-import;
N devices = N re-entries (or one export step). The app's Keychain write
needs a *working* identity — case 5 says ad-hoc cannot write; a plain Apple
Development identity (free personal team) yields the standard default-group
grant, which is the positive path Apple documents (again: inference, not
measured here). No signing coupling of the CLI to the app at all.

**D. Plaintext file sharing / a secret-spilling config key.** Rejected
outright — regresses what `SecretStore` exists to prevent; recorded only so
the option list is complete.

## Recommendation

**C for 2.3.** It is the only option whose happy path needs nothing from the
distribution pipeline of the CLI, keeps the app sandboxed (right posture for
a security product), and turns the failure mode from the silent
`ItemNotFound` misreport (A-without-a-team's-worth-of-signing, and today's
naive sandbox) into a visible "not imported yet" state we can design UI for.
Carry two explicit notes into 2.3:

1. The 2.3 card must treat "app Keychain write works" as its first
   acceptance gate — with the app's real signing identity (personal team is
   enough for self-use); this spike could only prove the negative half.
2. **A stays open as the long-term path**: if the operator ever decides CLI
   ships team-signed + notarized (likely a 2.x/3.0 distribution decision),
   switching the CLI to write group-tagged items and the app to read them
   collapses the import flow's drift problem. That decision is a card of its
   own, not a silent add-on to a UI card (matches the Phase-2 risk note).

For **2.4 (Siri/App Intents, widgets)**: an App Extension *inside* the app's
own App Group is unrelated to CLI sharing — any Apple identity with
provisioning for the group covers it. 2.0b's blocker surface does not apply
there; 2.4 only inherits C's constraint that the app reads its *own* items.

## Environment notes (repro-relevant)

- Sandbox engages only under a LaunchServices launch of a bundle — direct
  exec of the same signed binary is unsandboxed. Any future automation of
  this surface must use `open -W` and container-scoped result files.
- `security set-key-partition-list` on a freshly created keychain fails
  ("The specified item could not be found") both with and without `-s`, so
  silent `security`-CLI reads can't be pre-armed in a throwaway keychain —
  harmless for the conclusions (case 3 blocks exactly as an app would).
- Cross-identity reads that block on a prompt must be wrapped in kill
  timers; each such kill may flash an Allow dialog on the operator's
  screen. None were clicked.
- System `openssl` is LibreSSL 3.3.6 (`-addext` works; `file:` password
  sources behave differently than GNU openssl — use `pass:` for the
  synthetic p12).
- Cleanup: throwaway keychains deleted, default keychain + search list
  restored and verified after every run, LaunchServices registrations
  removed, no probe residue in `$HOME`; empty
  `~/Library/Containers/io.github.pom11.vigil-spike.*` dirs from the
  sandboxed runs may remain (deleting dirs was blocked in the worker
  sandbox; they hold only spike result files from this run).
