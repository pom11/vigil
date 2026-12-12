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

## Pull requests

Open a **draft** PR from a branch off `main`; the maintainer reviews and
squash-merges. Keep each PR to one task from the plan under `docs/plans/`, and
include the commands you ran and their output in the PR body.
