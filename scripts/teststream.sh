#!/usr/bin/env bash
# vigil local RTSP test source.
#
# Runs mediamtx in a throwaway docker container (OrbStack or any working docker
# context) and two host-side ffmpeg publishers feeding it a synthetic pattern:
#
#   rtsp://127.0.0.1:8554/main   testsrc2 1920x1080, H.264
#   rtsp://127.0.0.1:8554/sub    testsrc2 640x360,  H.265
#
# Those two are then relayed (`-c copy`, so they add no encoding load) under the
# Hikvision RTSP stream-path names, which is what Task 1.6b's channel sweep
# asks a device for — `<n>01` is that channel's main, `<n>02` its sub:
#
#   rtsp://127.0.0.1:8554/Streaming/Channels/101  copy of /main
#   rtsp://127.0.0.1:8554/Streaming/Channels/102  copy of /sub
#   rtsp://127.0.0.1:8554/Streaming/Channels/301  copy of /main
#   rtsp://127.0.0.1:8554/Streaming/Channels/302  copy of /sub
#
# Channel 2 (/201, /202) is deliberately absent: an NVR has gaps and a sweep
# must read one as an empty slot, not as a fault.
#
# Nothing here touches real devices. Everything is killed by `stop`.
#
# Usage:
#   scripts/teststream.sh start    pull + run mediamtx, publish /main and /sub
#   scripts/teststream.sh stop     kill the publishers, remove the container
#   scripts/teststream.sh status   show what is running and the two URLs (rc 0
#                                  always — it is a report, not a verdict)
#   scripts/teststream.sh check    liveness verdict for scripts/check.sh:
#                                  rc 0 only when mediamtx + both publishers
#                                  are up, else rc 1 naming what is missing
set -euo pipefail

IMAGE="bluenviron/mediamtx:1.22.1"
NAME="vigil-mediamtx"
PORT=8554
STATE_DIR="${TMPDIR:-/tmp}/vigil-teststream"

# The Hikvision-named relays: "<label> <target path> <source label>". Each one
# copies an already-published stream under an RTSP path shaped like a real
# Hikvision stream id, so a channel sweep can be exercised against paths a
# device would answer for — and against 201/202, which nothing serves.
RELAYS=(
  "ch101 Streaming/Channels/101 main"
  "ch102 Streaming/Channels/102 sub"
  "ch301 Streaming/Channels/301 main"
  "ch302 Streaming/Channels/302 sub"
)

log() { printf 'teststream: %s\n' "$*"; }
die() { printf 'teststream: %s\n' "$*" >&2; exit 1; }

need_docker() {
  command -v docker >/dev/null 2>&1 || die "docker not found — install OrbStack (https://orbstack.dev)"
  docker info >/dev/null 2>&1 || die "docker daemon not reachable — start OrbStack first"
}

need_ffmpeg() {
  command -v ffmpeg >/dev/null 2>&1 || die "ffmpeg not found — brew install ffmpeg"
}

container_exists() {
  [[ -n "$(docker ps -a -q --filter "name=^${NAME}$" 2>/dev/null)" ]]
}

container_running() {
  [[ -n "$(docker ps -q --filter "name=^${NAME}$" 2>/dev/null)" ]]
}

publisher_alive() {
  local pidfile="$STATE_DIR/$1.pid" pid
  [[ -f "$pidfile" ]] || return 1
  pid="$(cat "$pidfile")"
  [[ -n "$pid" ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  # pid reuse guard: only count it while the pid really is our ffmpeg
  [[ "$(ps -p "$pid" -o comm= 2>/dev/null)" == ffmpeg ]]
}

# All publisher labels, sources first: the two encoders, then the relays that
# copy them under Hikvision-shaped paths. Stop order is the reverse of this.
all_labels() {
  printf '%s\n' main sub
  local entry
  for entry in "${RELAYS[@]}"; do
    printf '%s\n' "${entry%% *}"
  done
}

wait_rtsp_port() {
  local i
  for i in $(seq 1 60); do
    if (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; then
      return 0
    fi
    container_running || die "mediamtx container died — check: docker logs $NAME"
    sleep 0.5
  done
  die "rtsp port $PORT never opened — check: docker logs $NAME"
}

cmd_start() {
  need_docker
  need_ffmpeg
  container_running && die "$NAME already running — scripts/teststream.sh stop first"
  local n
  for n in $(all_labels); do
    publisher_alive "$n" && die "publisher $n already running — scripts/teststream.sh stop first"
  done
  mkdir -p "$STATE_DIR"

  log "pulling $IMAGE"
  docker pull -q "$IMAGE" >/dev/null
  log "starting $NAME (rtsp :$PORT)"
  docker run -d --rm --name "$NAME" -p "${PORT}:8554" "$IMAGE" >/dev/null
  wait_rtsp_port

  log "publishing main -> rtsp://127.0.0.1:${PORT}/main (1920x1080 H.264)"
  nohup ffmpeg -nostdin -loglevel warning \
    -re -f lavfi -i testsrc2=size=1920x1080:rate=30 \
    -c:v libx264 -preset veryfast -tune zerolatency -pix_fmt yuv420p -g 30 \
    -f rtsp -rtsp_transport tcp "rtsp://127.0.0.1:${PORT}/main" \
    >"$STATE_DIR/main.log" 2>&1 &
  echo $! >"$STATE_DIR/main.pid"

  log "publishing sub -> rtsp://127.0.0.1:${PORT}/sub (640x360 H.265)"
  nohup ffmpeg -nostdin -loglevel warning \
    -re -f lavfi -i testsrc2=size=640x360:rate=30 \
    -c:v libx265 -preset veryfast -pix_fmt yuv420p -g 30 \
    -f rtsp -rtsp_transport tcp "rtsp://127.0.0.1:${PORT}/sub" \
    >"$STATE_DIR/sub.log" 2>&1 &
  echo $! >"$STATE_DIR/sub.pid"

  sleep 2
  local n
  for n in main sub; do
    if ! publisher_alive "$n"; then
      tail -n 5 "$STATE_DIR/$n.log" >&2 || true
      die "publisher $n exited early — see $STATE_DIR/$n.log"
    fi
  done

  # The Hikvision-named copies. `-c copy` only: a relay re-reads a stream the
  # sources above already encoded, so it costs a socket pair, not a core.
  local entry label path src
  for entry in "${RELAYS[@]}"; do
    read -r label path src <<<"$entry"
    log "relaying $src -> rtsp://127.0.0.1:${PORT}/${path}"
    nohup ffmpeg -nostdin -loglevel warning \
      -rtsp_transport tcp -i "rtsp://127.0.0.1:${PORT}/${src}" \
      -c copy -f rtsp -rtsp_transport tcp "rtsp://127.0.0.1:${PORT}/${path}" \
      >"$STATE_DIR/$label.log" 2>&1 &
    echo $! >"$STATE_DIR/$label.pid"
  done

  # A relay that cannot reach its source exits on its own; say so here rather
  # than leaving `check` to report it as a missing publisher.
  sleep 2
  for entry in "${RELAYS[@]}"; do
    read -r label path src <<<"$entry"
    if ! publisher_alive "$label"; then
      tail -n 5 "$STATE_DIR/$label.log" >&2 || true
      die "relay $label exited early — see $STATE_DIR/$label.log"
    fi
  done
  log "up. verify: ffprobe rtsp://127.0.0.1:${PORT}/main"
}

cmd_stop() {
  local n pid
  for n in $(all_labels); do
    if publisher_alive "$n"; then
      pid="$(cat "$STATE_DIR/$n.pid")"
      log "stopping $n publisher (pid $pid)"
      kill "$pid" 2>/dev/null || true
    fi
    rm -f "$STATE_DIR/$n.pid"
  done
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1 && container_exists; then
    log "stopping $NAME"
    docker stop "$NAME" >/dev/null 2>&1 || true
    docker rm -f "$NAME" >/dev/null 2>&1 || true
  fi
  log "stopped"
}

cmd_status() {
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    if container_running; then
      log "mediamtx: running ($IMAGE, rtsp :$PORT)"
    else
      log "mediamtx: not running"
    fi
  else
    log "mediamtx: unknown (docker not reachable)"
  fi
  local n
  for n in $(all_labels); do
    if publisher_alive "$n"; then
      log "publisher $n: running (pid $(cat "$STATE_DIR/$n.pid"))"
    else
      log "publisher $n: not running"
    fi
  done
  printf '\n'
  printf '  rtsp://127.0.0.1:%s/main   testsrc2 1920x1080, H.264\n' "$PORT"
  printf '  rtsp://127.0.0.1:%s/sub    testsrc2 640x360,  H.265\n' "$PORT"
  printf '\n  Hikvision-named copies (channel 2 is absent on purpose):\n'
  local entry label path src
  for entry in "${RELAYS[@]}"; do
    read -r label path src <<<"$entry"
    printf '  rtsp://127.0.0.1:%s/%s   copy of /%s\n' "$PORT" "$path" "$src"
  done
}

cmd_check() {
  # The liveness contract, owned here because the state (the container, the
  # pidfiles) is owned here. `status` above stays a human report at rc 0 — a
  # caller that needs a verdict MUST call `check`, never read `status`.
  # rc 0 only when every component is verified up; rc 1 names what is missing.
  local missing="" n
  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    missing="${missing}mediamtx (docker not reachable), "
  elif ! container_running; then
    missing="${missing}mediamtx, "
  fi
  while IFS= read -r n; do
    publisher_alive "$n" || missing="${missing}publisher $n, "
  done < <(all_labels)
  if [ -n "$missing" ]; then
    die "not up — missing: ${missing%, }"
  fi
  log "up — mediamtx + $(all_labels | tr '\n' ' ')up"
}

case "${1:-}" in
  start)  cmd_start ;;
  stop)   cmd_stop ;;
  status) cmd_status ;;
  check)  cmd_check ;;
  *) die "usage: scripts/teststream.sh start|stop|status|check" ;;
esac
