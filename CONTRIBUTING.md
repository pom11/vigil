# Contributing to vigil

## Dev setup

- macOS 14+ with a current Xcode (Swift 6.4 toolchain). `swift build` / `swift test`
  from the repo root.
- [OrbStack](https://orbstack.dev) (or any working docker context) and
  `brew install ffmpeg` — both only for the local RTSP test source below.
- Tracked files must never contain real host addresses or device names. Documented
  examples use TEST-NET ranges only (`192.0.2.0/24`, `198.51.100.0/24`,
  `203.0.113.0/24`). CI enforces this.
- vigil is read-only toward devices; nothing here should ever write to a camera.

## Local RTSP test source

`scripts/teststream.sh` serves two synthetic streams on localhost so stream code
can be developed and tested without any real camera:

| URL                          | Content                   | Codec  |
| ---------------------------- | ------------------------- | ------ |
| `rtsp://127.0.0.1:8554/main` | ffmpeg `testsrc2` pattern | H.264  |
| `rtsp://127.0.0.1:8554/sub`  | ffmpeg `testsrc2` pattern | H.265  |

Resolution is 1920x1080 for `/main` and 640x360 for `/sub`, both 30 fps — the
main/sub pair mirrors a real camera's primary + substream profiles.

```console
$ scripts/teststream.sh start     # pull + run mediamtx, publish both streams
$ scripts/teststream.sh status    # what is running, plus the two URLs
$ scripts/teststream.sh stop      # kill the publishers, remove the container
```

Under the hood: `mediamtx` runs in a throwaway container
(`docker run --rm -d --name vigil-mediamtx -p 8554:8554 bluenviron/mediamtx:1.22.1`,
image tag pinned), and two host-side `ffmpeg` processes publish the patterns into
it over RTSP/TCP. Publisher logs land in `$TMPDIR/vigil-teststream/`.

Verify the streams with ffprobe:

```console
$ ffprobe rtsp://127.0.0.1:8554/main   # expects: h264, 1920x1080
$ ffprobe rtsp://127.0.0.1:8554/sub    # expects: hevc, 640x360
```

## Checks: `scripts/check.sh`

CI runs `bash scripts/check.sh` as its battery — run it locally before
pushing to see the same verdicts. One table row per step:

| Step | What it checks |
| --- | --- |
| `build` | `swift build` |
| `test` | `swift test` (skipped by `--quick`) |
| `hygiene` | `scripts/hygiene.sh` — private addresses, forbidden trailers, PEM headers |
| `scrub` | forbidden strings in the diff vs the base, plus hosts from the local config (values never printed) |
| `gates` | the gate scripts' own harnesses under `scripts/tests/` |
| `smoke` | RTSP test-source liveness — runs only with `VIGIL_STREAM_SMOKE=1` |

Settings (env):

- `VIGIL_CHECK_ONLY` — comma list of steps to run (default `all`).
  Unknown names are refused with exit 2 and the valid list; a typo can no
  longer skip every step and still report green. If no step ends up
  running, the battery exits 2 with `NOT green`, never 0.
- `VIGIL_CHECK_DIR` — repo to run against (default: this repo root).
- `VIGIL_SCRUB_BASE` — diff base for `scrub` (default `origin/main`).
- `VIGIL_LOG_RANGE` — commit-message range passed to `hygiene.sh`.
- `VIGIL_CONFIG` — config path: `scrub` harvests host values from it, and
  the test run inherits it as its state directory. When unset, check.sh
  gives the test run a fresh mktemp sandbox instead.
- `VIGIL_STREAM_SMOKE=1` — run the `smoke` step.

## Where the checks run

CI splits the work across two runners. `build-test` needs a Swift toolchain
and stays on `macos-15`. `hygiene` is the public-repo content gate plus the
gate scripts' own harnesses — bash, `git` and `grep` and nothing else — so it
runs on `ubuntu-latest`, where it never waits behind the Mac runner pool.

That split is a constraint on the scripts, not just on CI: anything in
`scripts/hygiene.sh`, `scripts/check.sh` or `scripts/tests/` has to work on
both userlands, so no BSD-only or GNU-only tool (`sed -i`, `grep -P`,
`stat -f`, BSD `date`) and no bash beyond 3.2, the macOS default — the
harnesses run under bash 3.2 locally and bash 5.2 in CI. Each harness also
carries a case-count floor: fewer cases executed than the file holds is a
failure, never a green `N/N`.

```console
$ bash scripts/hygiene.sh .                 # the content gate alone
$ bash scripts/tests/hygiene_test.sh        # one harness
```

## Pull requests

Open a **draft** PR from a branch off `main`; the maintainer reviews and
squash-merges. Keep each PR to one task from the plan under `docs/plans/`, and
include the commands you ran and their output in the PR body.
