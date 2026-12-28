#!/bin/bash
# 2.5C soak driver: the 4-session, 10-minute local gate, as a command
# line the reviewer can run verbatim.
#
# What it does:
#   1. starts the repo's local RTSP test source (scripts/teststream.sh);
#   2. builds the app + tests, and runs ONLY the soak test, with the
#      opt-in marker touched for the duration (removed after);
#   3. prints the raw per-minute memory table from the test's stdout.
#
# The 1.16 soak is opt-in by law (same rule as the Keychain gate: a
# hosted test inherits neither shell env nor argv — the switch is a
# marker FILE), so this script is the only path that flips it.
#
# Refuses to run over a busy machine: the local source must answer
# first, and the memory numbers only mean something when the gate
# actually reads the process the soak lives in.
#
# bash 3.2 (macOS default): no nested process substitution, no
# `|| { ...; continue; }`.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
DERIVED="$HERE/build/DerivedData"
MARKER="$HOME/.vigil-soak-gate"
SECONDS_FILE="$HOME/.vigil-soak-seconds"
LOG=${VIGIL_SOAK_LOG:-$HERE/build/soak-latest.log}

cleanup() {
    rm -f "$MARKER"
    "$ROOT/scripts/teststream.sh" stop || true
}
trap cleanup EXIT

echo "== local RTSP source =="
# LIVENESS, not presence: right after `teststream.sh stop` (the trap of a
# previous run), `docker ps` still lists the stopping container, so a bare
# `status || start` guard passes while :8554 REFUSES connections - the
# soak then dials a dead port and the production backoff never gives up
# (MEASURED 2.5C: the 10-min leg hung an hour on SO_ERROR 61 at
# 127.0.0.1:8554). Ask the port itself: a TCP connect answers only when
# mediamtx is really up.
port_up() {
    nc -z -G 2 127.0.0.1 8554 >/dev/null 2>&1
}

if ! port_up; then
    "$ROOT/scripts/teststream.sh" stop 2>/dev/null || true
    "$ROOT/scripts/teststream.sh" start
    waited=0
    while ! port_up; do
        waited=$((waited + 2))
        if [ "$waited" -ge 60 ]; then
            echo "teststream: rtsp port never came up - refusing to soak a dead port" >&2
            exit 1
        fi
        sleep 2
    done
fi
"$ROOT/scripts/teststream.sh" status

echo "== opt-in marker =="
touch "$MARKER"
# Short dry run: VIGIL_SOAK_SECONDS=60 ./apps/Vigil/soak.sh
if [ -n "${VIGIL_SOAK_SECONDS:-}" ]; then
    printf '%s\n' "$VIGIL_SOAK_SECONDS" > "$SECONDS_FILE"
    echo "   soak duration override: $VIGIL_SOAK_SECONDS s ($SECONDS_FILE)"
fi

mkdir -p "$(dirname "$LOG")"
echo "== xcodegen =="
xcodegen generate --spec "$HERE/project.yml" >/dev/null

echo "== soak: 4 local sessions, per-minute phys_footprint + resident_size =="
set +e
xcodebuild test \
    -project "$HERE/Vigil.xcodeproj" -scheme VigilMac \
    -destination 'platform=macOS' -derivedDataPath "$DERIVED" \
    -only-testing:VigilMacTests/WallSoakTests \
    CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO \
    2>&1 | tee "$LOG" | grep -E "^soak |Test Suite|Test Case.*(passed|failed)|error:|\*\* TEST"
rc=${PIPESTATUS[0]}
set -e

echo "== log: $LOG =="
exit "$rc"
