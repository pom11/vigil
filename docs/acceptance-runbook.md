# Phase 1 acceptance runbook (operator-run, real devices)

Task 1.13. Run by the operator, on the lab network, against the real devices.
No automated test substitutes for this document: FakeCam and the local test
stream are development-only and never pass a phase gate.

Companion: `docs/acceptance.md` records the masked results (created when the
first run completes). This runbook only tells you what to type and what pass
looks like.

## Before you start

- Build the binary from the exact `main` commit under test, in a checkout:

      swift build -c release

  Run it as `.build/release/vigil`. **Never install** a vigil binary as an app,
  cask, or into `/usr/local` on the test machine.
- Everything below assumes the default config location
  (`~/Library/Application Support/vigil/vigil.toml`) and the Keychain service
  `io.github.pom11.vigil`. To keep the lab run fully separate, you may set
  `VIGIL_CONFIG=/tmp/vigil-acceptance/vigil.toml` for every command — then the
  lockout state file lives beside that config too.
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
2. **Passwords never touch argv.** Either pipe them on stdin with
   `--password-stdin`, or let `device add` prompt you on a terminal. A
   password in a command line lands in shell history.
3. **This phase is read-only toward devices.** `probe`, `snap`, `doctor`,
   `discover` and `ls` only read. There is no write command to be careless
   with, and no PTZ anywhere in the CLI.
4. **`vigil device unlock <id>` clears only the local guard**, after you have
   confirmed on the device that the account is not (or is again not) locked.
   It never resends anything by itself.

## Device order

Start with **the Hikvision NVR over RTSP** — "work with what we have": it is
reachable over RTSP only, has no HTTP API, and its 6 live channels arrive with
gaps. It exercises the paths where a bug would be worst (derived channel
numbers, honest `unknown` rows). The two devices with HTTP APIs (the
Hikvision camera and the Axis camera) come after.

## Step 1 — add the RTSP-only NVR

    printf '%s\n' '<operator types the password>' | \
      .build/release/vigil device add nvr --vendor hikvision \
        --host <nvr-address> --no-http --user <user> --password-stdin

Pass:

- rc `0`; a one-line confirmation naming the device id.
- `grep -c -i 'password\|passwd\|secret\|token' "$HOME/Library/Application Support/vigil/vigil.toml"` → `0`
  (with `VIGIL_CONFIG` set, grep that file instead). The config holds **no
  password key at all** — not empty, not a placeholder.
- One Keychain item was created for the device (service
  `io.github.pom11.vigil`, account = the device id).

    .build/release/vigil device ls

Pass: `nvr` listed, RTSP port, no HTTP port column value.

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

For the Hikvision camera and the Axis camera, in either order:

    printf '%s\n' '<operator types the password>' | \
      .build/release/vigil device add <id> --vendor <hikvision|axis> \
        --host <address> --http-port <api-port> --user <user> --password-stdin
    # https devices only: add  --tls  and a first probe will print the
    # served certificate fingerprint and name the --pin line; re-add with
    # --pin <that 64-hex fingerprint>. No connection is made to an unpinned
    # https device — that refusal is the designed behavior, not a bug.

    .build/release/vigil device probe <id>
    .build/release/vigil snap <id> -o /tmp/acc-<id>-main.jpg
    .build/release/vigil snap <id> --profile sub -o /tmp/acc-<id>-sub.jpg

Pass, per device:

- `probe`: rc `0`, identity fields (vendor's model/serial/firmware) match
  what the device's own admin page says; channel list complete.
- `snap` main: rc `0`, a real JPEG at the path, the path echoed on stdout,
  and the image is the **right camera at the right channel** — with the
  Axis device, remember channels are 1-based and profiles are synthesized:
  a snapshot of the wrong view is a finding even though rc is `0`.
- `snap --profile sub`: rc `0`, a visibly lower-resolution JPEG of the same
  view.
- Exit codes you may legitimately see and what they mean:
  `2` usage/config problem (fix the command), `3` device unreachable
  (network/power), `4` credential refused once — **stop, see rule 1**,
  `5` certificate not yet pinned (add the `--pin`).

## Step 5 — the whole fleet through doctor

    .build/release/vigil doctor

Six checks per device, always in this order; the command's own rc is `0`
when no row says stop, `1` when any row is `fail`, and each row also carries
its own summary. How to read each check:

| check | what it asks | the honest pattern on our lab set |
|---|---|---|
| `reachable` | one identity request answered? | `ok` on the two HTTP devices; `unknown` ("no HTTP API configured") on the NVR — that is the config telling the truth, not a fault |
| `auth` | does the stored credential authenticate, asked **once**? | `ok`; a `fail`/`403` means the device refused — stop, rule 1 |
| `admin_user` | is the configured user an admin on the device? | `ok` or `warn`/`unknown` are all acceptable facts; a refusal is never reported as `fail` |
| `tls` | is an https device pinned to the served certificate? | a **`warn` naming plain HTTP as the unencrypted-digest risk is the expected, correct row** for the lab's http devices — it is a standing fact with a named fix, not a fault; `ok` only appears for https + matching pin; on the NVR the no-HTTP-to-pin `warn` is the honest config answer |
| `substream` | does the sub stream URL answer? | `ok` on HTTP devices via the snapshot path; on the NVR this is the one real check made, over RTSP — expect `ok` |
| `clock_skew` | device `Date` header vs your clock | `ok` within tolerance; `warn` with a seconds delta is a fact to note, not a gate failure |

Pass for the step: every device has a row, no invented facts, and no check
knocked twice — a doctor run must never produce a second auth attempt per
device (the device logs from step 6 are the evidence).

## Step 6 — the lockout drill (deliberate, throwaway, ONE failure)

This step exists to prove vigil spends exactly one failed login. It will make
the device record **exactly one** failed authentication. Do it against a
throwaway entry, never your working device ids, and never repeat a wrong
password outside this sequence.

    printf '%s\n' 'deliberately-wrong-password' | \
      .build/release/vigil device add lockout-drill --vendor hikvision \
        --host <lab-camera-address> --http-port <api-port> --user <user> --password-stdin
    .build/release/vigil device probe lockout-drill    # expect: exit 4, one auth attempt
    .build/release/vigil device probe lockout-drill    # expect: exit 4 AGAIN, with ZERO network traffic

Pass:

- First probe: rc `4`, a message naming the refused credential and
  `vigil device unlock lockout-drill`.
- Second probe: rc `4` again, **immediately** (no timeout delay — the guard
  refuses without opening a socket).
- **The device's own log is the verdict**: read it (device admin page, or
  your NVR's log view) and confirm exactly **one** failed login from this
  machine for this account across both probes. More than one is a gate
  failure — record it and stop the acceptance run.
- Cleanup:

      .build/release/vigil device unlock lockout-drill
      .build/release/vigil device rm lockout-drill

  (`rm` removes the config entry and its Keychain item; the unlock first
  clears the local guard record — order is cosmetic, both must be gone.)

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
