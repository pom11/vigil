# vigil

Local-first viewer for **Hikvision** and **Axis** IP cameras and recorders: a
macOS CLI (add, probe, snapshot, doctor over ISAPI, VAPIX, and RTSP; discover
over LAN multicast) plus an early macOS app. For people who run their own
cameras and want to script them. No cloud, no account, no telemetry. MIT.
Read-only toward devices: no write path exists today.

## Install

No releases exist. Build from source (macOS 14+, a current Xcode, Swift 6.4):

    swift build -c release        # binary at .build/release/vigil

## First use

    vigil device add cam-1 --vendor hikvision --host 192.0.2.10 --http-port 80 --user admin
    vigil device probe cam-1
    vigil snap cam-1 -o /tmp/cam-1.jpg
    vigil doctor

`add` prompts for the password (echo off) and stores it in the macOS Keychain
(service `io.github.pom11.vigil`, account = device id); never in argv, history,
or the config file. Pipe it with `--password-stdin` for scripting.

## Commands

    vigil device add <id> --vendor hikvision|axis --host <host> --user <user> [--http-port <p> | --no-http] [--rtsp-port <p>] [--tls] [--pin <64-hex>] [--name <text>] [--password-stdin]
    vigil device ls
    vigil device rm <id>
    vigil device probe <id>
    vigil device unlock <id>
    vigil snap <id>[/<channel>] [-o <file>] [--profile main|sub]
    vigil doctor
    vigil discover [--timeout <seconds>]

- A device id: lowercase letters, digits, `-`; starts with a letter or digit; at most 32 characters.
- `device add` refuses an id that is already configured; an `rm` then a fresh `add` rewrites its Keychain item and clears its lockout record — re-add a working device only on purpose.
- `snap`: one JPEG, path printed; channel defaults to 1, output to `./<id>-<channel>-<timestamp>.jpg`; needs the device's HTTP API — an `--no-http` device refuses.
- `doctor`: six checks per device (reachable, auth, admin_user, tls, substream, clock_skew); never a second auth attempt per device.
- `discover`: LAN broadcast, no credentials, writes nothing; `--timeout`: more than 0, at most 60 s, default 3.
- All commands take `--json`; stdout stays machine-readable, diagnostics go to stderr.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | ok (a quiet `discover` is also 0) |
| 1 | `doctor`: a device row says fail; also `device add` given both `--http-port` and `--no-http` |
| 2 | usage or config to fix: unknown id, bad camera reference, malformed config |
| 3 | device unreachable or the request did not complete |
| 4 | credential problem: the device refused the stored password, or none is stored |
| 5 | TLS pin trouble: pin mismatch, or an https device with no pin |
| 64 | the parser's own usage error: unknown flag, missing value, bad `--vendor` or `--profile` value |

After a device refuses a password, vigil does not send it to that device
again — the next command exits 4 at once, without a socket. Records live in
`lockout.json`, beside the config; `vigil device unlock <id>` clears one device.

## Settings

Config: `~/Library/Application Support/vigil/vigil.toml`; `VIGIL_CONFIG`
relocates it, and `lockout.json` beside it moves too. One `[[devices]]` table per device (the singular `[[device]]` is silently ignored):

| Key | Default | Meaning |
|---|---|---|
| `id` | required | device id, spelling as above |
| `vendor` | required | `hikvision` or `axis` |
| `host` | required | host or address, IPv6 in brackets |
| `http_port` | absent = none | HTTP API port; `0` also means none |
| `rtsp_port` | `554` | RTSP port |
| `tls` | `false` | reach the HTTP API over https |
| `username` | required | device user |
| `tls_pin` | none | 64-hex SHA-256 of the served certificate (https) |
| `name` | none | display name |
| `max_channels` | `16` | highest channel number vigil asks about; 1–256 |

There is no `set` or `edit` command: to change an existing device's port, user,
or pin, edit `vigil.toml`. A hand-edited file is checked at load, and a bad
line fails the load with a usage error naming the device and the key — never a
silent default: a port outside 1…65535, a `tls_pin` that is not 64 hex
characters (the separators the device UIs print are tolerated), a
`max_channels` outside 1…256, or a key vigil does not know all refuse the
file. A `password`, `passwd`, or `secret` key is refused too.
`device rm` leaves a lockout record behind; re-adding the id clears it —
and if that clearing itself fails (a corrupt `lockout.json`), the add still
completes and says so with a WARNING; it does not fail.

Passwords live in the Keychain only; before consulting it, vigil checks
`VIGIL_PASSWORD_<ID>` in the environment — id upper-cased, `-` written as `_`
(e.g. `VIGIL_PASSWORD_NVR_1`); empty counts as unset.

## macOS app

`apps/Vigil`: one window, two panes — a read-only Devices list (the same config
the CLI reads) and a Wall grid, at most 4 tiles. No user settings. Generate the
project with `xcodegen generate --spec apps/Vigil/project.yml` (never
hand-edited); `apps/Vigil/README.md` has the exact build and test commands CI
runs.

## Updating

No releases exist. Update = `git pull` + rebuild (CLI: `swift build -c release`;
app per `apps/Vigil/README.md`).

## Known limits

- No terminal video and no `watch` command (a later phase, `ROADMAP.md`).
- No events, no tours, no clips. No PTZ — nothing writes to a device.
- No iOS app. The app never auto-updates.
- Fixed runtime limits, no flags: 5 s per HTTP request, 8 MiB max response
  body, 4 concurrent RTSP probe slots at 8 s each.

## Deeper docs

`docs/acceptance-runbook.md` — the operator-run phase gate on real devices:
exact invocations, expected output, device-safety rules.
`apps/Vigil/README.md` — app build and test. `CONTRIBUTING.md` — dev setup,
the `scripts/check.sh` battery and its settings, local RTSP test source.
`ROADMAP.md` — phases. Design, plan, research:
`docs/design`, `docs/plans`, `docs/research`.

Built on [IPCamKit](https://github.com/steelbrain/IPCamKit) (RTSP) and
VideoToolbox. Sibling project: [gateclerk](https://github.com/pom11/gateclerk).
