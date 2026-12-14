# Phase 1 acceptance runbook (operator-run, real devices)

Task 1.13. Run by the operator, on the lab network, against the real devices.
No automated test substitutes for this document: FakeCam and the local test
stream are development-only and never pass a phase gate.

The lab devices are **already configured** — their entries live in
`~/Library/Application Support/vigil/vigil.toml` and their secrets in the
Keychain service `io.github.pom11.vigil`. This runbook reads and exercises
what is configured; it never re-adds a configured device.

Companion: `docs/acceptance.md` records the masked results (created when the
first run completes). This runbook only tells you what to type and what pass
looks like.

## Before you start

- Build the binary from the exact `main` commit under test, in a checkout:

      swift build -c release

  Run it as `.build/release/vigil`. **Never install** a vigil binary as an app,
  cask, or into `/usr/local` on the test machine.
- Commands below use the default config location
  (`~/Library/Application Support/vigil/vigil.toml`) and the Keychain service
  `io.github.pom11.vigil`. You may set
  `VIGIL_CONFIG=/tmp/vigil-acceptance/vigil.toml` for every command — the
  lockout state file then lives beside that config too. **But `VIGIL_CONFIG`
  isolates only the TOML file:** the Keychain service is one global namespace
  and the account name is the device id. An id that is new to your synthetic
  config still collides with a real device over the Keychain. Before any
  `device add` anywhere in this runbook, check the id against
  `vigil device ls`; give the step 6 drill id a unique prefix such as
  `accept-<date>-drill`.
- Type device addresses at the prompt or paste from your own manager; never
  copy an address out of this document, and never write a real address,
  serial, or username into any committed file. Examples here use TEST-NET
  addresses (`192.0.2.x`) or angle-bracket placeholders.

## The rules that protect the devices

1. **One attempt per credential per run.** Hikvision cameras lock an IP after
   a few consecutive auth failures. vigil's lockout guard keeps its promise:
   once a device rejects a credential, the guard records it and **never re-
   sends that credential** — the next command exits `4` and names
   `vigil device unlock <id>` without opening a socket. Do not "try again"
   outside vigil either; a re-typed password at a device's own web UI spends
   the same budget. If a password is wrong, stop and fix the password before
   the next command.
2. **Passwords never touch argv, never reach shell history.** The preferred
   route is the `device add` prompt: run the command **without**
   `--password-stdin` and vigil asks on the terminal with echo off (question
   on stderr, one read, nothing written to config). If you must pipe, keep the
   value out of history:

       read -rs P; printf '%s\n' "$P" | .build/release/vigil device add … \
         --password-stdin; unset P

3. **Never re-add a configured device.** A successful `device add` for an id
   writes that id's Keychain item and clears the id's stored rejection —
   re-adding a working device silently rewrites its secret and zeroes its
   lockout budget. The only carve-out is a first pin of an https device
   (step 4), which this runbook flags at the point of use.
4. **This phase is read-only toward devices.** `probe`, `snap`, `doctor`,
   `discover` and `ls` only read. There is no write command to be careless
   with, and no PTZ anywhere in the CLI.
5. **`vigil device unlock <id>` clears only the local guard**, after you have
   confirmed on the device that the account is not (or is again not) locked.
   It never resends anything by itself.

## Device order

Start with **the Hikvision NVR over RTSP** — "work with what we have": it is
reachable over RTSP only, has no HTTP API, and its 6 live channels arrive with
gaps. It exercises the paths where a bug would be worst (derived channel
numbers, honest `unknown` rows). The two devices with HTTP APIs (the
Hikvision camera and the Axis camera) come after.

## Step 1 — read the configured baseline

    .build/release/vigil device ls
    .build/release/vigil doctor

Pass:

- `device ls` lists the lab set: the RTSP-only NVR (RTSP port, no HTTP port
  column value) and the two HTTP-API devices. **If any lab device is missing
  or the list is wrong, STOP** — the baseline is not what the plan assumes.
  Do not repair it with `device add` (rule 3).
- No secret material anywhere near the config:

      grep -c -i 'password\|passwd\|secret\|token' "$HOME/Library/Application Support/vigil/vigil.toml"

  → `0` (with `VIGIL_CONFIG` set, grep that file instead). The config holds
  **no password key at all** — not empty, not a placeholder.
- Keychain: one item per device id, service `io.github.pom11.vigil`, account =
  device id. Count them only (Keychain Access.app, or
  `security dump-keychain | grep -c io.github.pom11.vigil` prints one number);
  never copy item contents anywhere.
- The `doctor` run is the same fleet-wide baseline detailed in step 5 — run
  it once here as the "before" record, and once at step 5 as the formal
  check. Identical output between the two is itself evidence.

## Step 2 — probe the NVR (the gap-tolerant path)

    .build/release/vigil device probe nvr

Pass:

- rc `0`.
- A channel table listing the RTSP-visible channels. **Gaps are correct**:
  the NVR exposes 6 live channels out of its configured slots; missing
  numbers are not failures, invented numbers are.
- No identity block invented: an RTSP-only device answers with channels,
  never with a model/serial guessed from nowhere.

    .build/release/vigil device probe nvr --json

Pass: rc `0`; same facts as the table; every channel entry's number present;
any channel the probe could not enumerate appears with its error string, and
rc stays `0` only if at least the DESCRIBE-level reachability was proven.

## Step 3 — snapshot expectations on an RTSP-only device

    .build/release/vigil snap nvr/1

A snapshot needs the device's HTTP API, which this NVR does not have. **Pass
here is an honest refusal, not a JPEG.** The channel list itself is
RTSP-readable, so the refusal must come at the snapshot stage, and the
gate property is the **device's own log**: vigil makes no HTTP request and
spends no auth attempt for this command. Record the exact sentence and the
rc — it is the config saying there is no HTTP API, and it must name that
reason. Do not treat a specific rc as the pass condition (the honest answer
may surface as a config refusal or as an un-dialable-socket timeout
depending on where the client notices the missing port); do treat a JPEG, a
password prompt, or an auth entry in the device log as gate failures.

## Step 4 — the two HTTP-API devices

Both are configured already (step 1). For each, in either order:

    .build/release/vigil device probe <id>
    .build/release/vigil snap <id> -o /tmp/acc-<id>-main.jpg
    .build/release/vigil snap <id> --profile sub -o /tmp/acc-<id>-sub.jpg

Pass, per device:

- `probe`: rc `0`, identity fields (vendor's model/serial/firmware) match
  what the device's own management page says; channel list complete.
- `snap` main: rc `0`, a real JPEG at the path, the path echoed on stdout,
  and the image is the **right camera at the right channel** — with the
  Axis device, remember channels are 1-based and profiles are synthesized:
  a snapshot of the wrong view is a finding even though rc is `0`.
- `snap --profile sub`: rc `0`, a visibly lower-resolution JPEG of the same
  view.
- **https-only carve-out to rule 3:** an https device added without a pin
  exits `5` and prints the served fingerprint with a named
  `vigil device add <id> … --pin <64-hex>` line. That single re-add — same
  identity plus `--pin`, password typed at the prompt — is the only
  permitted re-add of a configured id. Record that it rewrote the id's
  Keychain item and reset its guard.
- Exit codes you may legitimately see and what they mean:
  `2` usage/config problem (fix the command), `3` device unreachable
  (network/power), `4` credential refused once — **stop, see rule 1**,
  `5` certificate not yet pinned (the carve-out above).

## Step 5 — the whole fleet through doctor

    .build/release/vigil doctor

Six checks per device, always in this order; the command's own rc is `0`
when no row says stop, `1` when any row is `fail`, and each row also carries
its own summary. How to read each check:

| check | what it asks | the honest pattern on our lab set |
|---|---|---|
| `reachable` | one identity request answered? | `ok` on the two HTTP devices; `unknown` ("no HTTP API configured") on the NVR — that is the config telling the truth, not a fault |
| `auth` | does the stored credential authenticate, asked **once**? | `ok`; a `fail`/`403` means the device refused — stop, rule 1 |
| `admin_user` | is the configured user an administrator on the device? | `ok`, `warn` and `unknown` are all acceptable facts; a refusal is never reported as `fail` |
| `tls` | is an https device pinned to the served certificate? | a **`warn` naming plain HTTP as the unencrypted-digest risk is the expected, correct row** for the lab's http devices — it is a standing fact with a named fix, not a fault; `ok` only appears for https + matching pin; on the NVR the no-HTTP-to-pin `warn` is the honest config answer |
| `substream` | does the sub stream URL answer? | `ok` on HTTP devices via the snapshot path; on the NVR this is the one real check made, over RTSP — expect `ok` |
| `clock_skew` | device `Date` header vs your clock | `ok` within tolerance; `warn` with a seconds delta is a fact to note, not a gate failure |

Pass for the step: every device has a row, no invented facts, and no check
knocked twice — a doctor run must never produce a second auth attempt per
device (the device logs from step 6 are the evidence).

## Step 6 — the lockout drill (deliberate, throwaway, ONE failure)

This step exists to prove vigil spends exactly one failed login. It will
make the device record **exactly one** failed authentication — that
attempt is spent from the real device's actual failed-login budget for that
user and is **not recoverable** by anything vigil does; only the device's
own reset policy returns it. Do it against a throwaway id under a unique
prefix (`accept-<date>-drill`), never a configured id, and never repeat a
wrong password outside this sequence.

1. Confirm the id is new to BOTH namespaces (rule 3's reason):

       .build/release/vigil device ls                       # no match
       security find-generic-password -a "accept-<date>-drill" \
         -s io.github.pom11.vigil >/dev/null 2>&1 && echo EXISTS || echo new

   Proceed only on `new`.
2. Add it typed at the prompt (no `--password-stdin`, no password in
   history), entering a **deliberately wrong** value when prompted:

       .build/release/vigil device add accept-<date>-drill --vendor <vendor> \
         --host <lab-camera-address> --http-port <api-port> --user <user>

3. The drill itself:

       .build/release/vigil device probe accept-<date>-drill   # exit 4, one auth attempt
       .build/release/vigil device probe accept-<date>-drill   # exit 4 AGAIN, ZERO network traffic

Pass:

- First probe: rc `4`, a message naming the refused credential and
  `vigil device unlock accept-<date>-drill`.
- Second probe: rc `4` again, **immediately** (no timeout delay — the guard
  refuses without opening a socket).
- **The device's own log is the verdict**: read it (device management page, or
  your NVR's log view) and confirm exactly **one** failed login from this
  machine for this account across both probes. More than one is a gate
  failure — record it and stop the acceptance run.
- Cleanup:

      .build/release/vigil device unlock accept-<date>-drill
      .build/release/vigil device rm accept-<date>-drill

  (`rm` removes the config entry and its Keychain item; the unlock first
  clears the local guard record — order is cosmetic, both must be gone.
  Neither removes the one failure the device itself counted.)

## Step 7 — discover (LAN broadcast, no credentials)

Run the security-fix build (the fix for the discover hint/table injection,
card `t_5c5d2a2b`) if it has landed; note in the results which build you
used.

    .build/release/vigil discover --timeout 3

Pass:

- rc `0` — with or without answers. A quiet network exiting `0` with the
  "no device answered" line is a **pass**, not an error.
- Our lab devices may or may not answer (multicast across VLANs often does
  not); either outcome is recorded, neither is a gate failure.
- The table renders host/vendor/model/serial/source with no raw control
  characters, and each hint line is a copy-paste-safe
  `vigil device add …` — on the fixed build, hostile device strings arrive
  `<host>`-masked or single-quoted.
- A hint line is a suggestion, not a runnable command: it carries
  `--user '<user>'` as a deliberate placeholder, and you run it only for an
  id that `device ls` proves is new (rule 3). For this acceptance run,
  **run no hint at all** — just confirm the lines render safe.
- **Nothing is added, written, or changed** — `device ls` output identical
  before and after is the evidence.

## Recording results

Create/update `docs/acceptance.md` with one block per step: the exact command
**as typed with placeholders for addresses/users**, the rc, the masked output,
and the date + `main` commit under test. Masking is total: no real host,
address, serial, username, or certificate fingerprint — a value that would
identify your network does not go in the file even partially. TEST-NET
placeholders stand in for anything removed.

**The phase gate is met when every step above passes** — the plan's bar, with
two explicit carve-outs that are pass-by-design: the NVR's
`unknown`-family doctor rows, and the step-3 refusal on an HTTP-only
command.
