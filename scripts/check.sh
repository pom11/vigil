#!/bin/bash
# Vigil battery: one command for workers, the orchestrator and CI.
#
# Steps (skippable via VIGIL_CHECK_ONLY, comma list; default all):
#   build    swift build
#   test     swift test            (skipped by --quick)
#   hygiene  scripts/hygiene.sh
#   scrub    forbidden-string scan of the diff vs the base + local-config
#            host check: any `host` value from the local config that appears
#            in tracked files or the diff fails (value never printed)
#   gates    the gate scripts' own harnesses, scripts/tests/*_test.sh —
#            hygiene.sh and this script's counting are only as good as
#            those, so CI and check.sh both run them
#   smoke    RTSP test-source liveness (scripts/teststream.sh check); runs ONLY
#            when VIGIL_STREAM_SMOKE=1 (Phase 2 expands this into the full
#            probe smoke)
#
# Prints a `step | rc | detail` table (test count, warning count) and exits
# non-zero if any step fails, or if no step ran at all.
#
# Usage:   scripts/check.sh [--quick]
#          VIGIL_CHECK_ONLY   comma list of steps to run (default: all).
#                            Unknown names are a usage error: exit 2 with
#                            the bad token and the valid list — a typo
#                            used to skip every step and still print green.
#          VIGIL_CHECK_DIR    repo to run against (default: this repo root)
#          VIGIL_LOG_RANGE    commit-message range passed to hygiene.sh
#          VIGIL_SCRUB_BASE   diff base (default: origin/main)
#          VIGIL_CONFIG       config path. When set, it is BOTH the config
#                            the scrub step reads hosts from AND the state
#                            directory swift test inherits. When unset,
#                            scrub reads the default location
#                            (~/Library/Application Support/vigil/vigil.toml)
#                            and the test run gets a fresh mktemp sandbox
#                            instead — never the operator's state dir.
#          VIGIL_TEST_TRANSCRIPT  test-step seam for scripts/tests/
#                            testcount_test.sh: count from this captured
#                            `swift test` transcript instead of running
#                            the suite (the suite verdict is not exercised
#                            on this path; count column only)
#          VIGIL_STREAM_SMOKE run the smoke step when =1
#
# bash 3.2 (macOS default): no nested process substitution, no
# `|| { ...; continue; }`. Keep those out.

set -u

SELF_DIR=$(cd "$(dirname "$0")" && pwd)
TARGET=${VIGIL_CHECK_DIR:-$SELF_DIR/..}
if ! cd "$TARGET" 2>/dev/null; then
  echo "check: cannot enter directory: $TARGET" >&2
  exit 2
fi

if [ "${1:-}" = "--quick" ]; then
  QUICK=1
elif [ $# -gt 0 ]; then
  echo "usage: check.sh [--quick]" >&2
  exit 2
else
  QUICK=0
fi

ONLY=${VIGIL_CHECK_ONLY:-all}

# A typo in ONLY used to match no step: every row printed `skipped`,
# skipped rows are not failures, and the battery still printed "all steps
# green", rc 0 — the merge gate reporting success off zero executed work.
# Validate against the literal step list BEFORE anything runs. Empty
# tokens (from "", ",", "a,,b") are tolerated here and land in the
# "no step ran" verdict at the bottom; unknown tokens are a usage error
# naming the token and the valid names.
bad=""
set -f              # the tokens are user input: never glob them
old_ifs=$IFS
IFS=,
for tok in $ONLY; do
  case "$tok" in
    all|build|test|hygiene|scrub|smoke|gates) ;;
    *) bad="${bad:+$bad, }$tok" ;;
  esac
done
IFS=$old_ifs
set +f
if [ -n "$bad" ]; then
  echo "check.sh: unknown step(s) in VIGIL_CHECK_ONLY: ${bad}" >&2
  echo "valid steps: all, build, test, hygiene, scrub, smoke, gates" >&2
  exit 2
fi

# --- config sandbox -----------------------------------------------------------
# VIGIL_CONFIG has two roles here, deliberately kept apart:
#   REAL_VIGIL_CONFIG — the operator's actual config (the environment value
#     when set, else the default location). Only the scrub step reads it,
#     read-only, to harvest local host values.
#   VIGIL_CONFIG (exported to a fresh mktemp dir when unset) — inherited by
#     swift test, so a test that resolves a default state path at all
#     (LockoutGuard, VigilConfig) lands in the sandbox, never in
#     ~/Library/Application Support/vigil/. This is the runtime half; the
#     hygiene `bareguard` rule is the static half.
REAL_VIGIL_CONFIG=${VIGIL_CONFIG:-$HOME/Library/Application Support/vigil/vigil.toml}
if [ -z "${VIGIL_CONFIG:-}" ]; then
  VIGIL_SANDBOX_DIR=$(mktemp -d)
  export VIGIL_CONFIG="$VIGIL_SANDBOX_DIR/vigil.toml"
fi

only() { # only <step> -> 0 when the step must run
  case ",${ONLY}," in
    *,all,*|*,"$1",*) return 0 ;;
    *) return 1 ;;
  esac
}

NMS=()
RCS=()
DTS=()
RUNN=0   # steps actually EXECUTED; a battery that ran nothing is never green
step_add() { NMS+=("$1"); RCS+=("$2"); DTS+=("$3"); }

first_error() { # first_error <captured-output> -> first error: line, or last line
  local e
  e=$(printf '%s\n' "$1" | grep -E 'error:' | head -1)
  if [ -n "$e" ]; then printf '%s' "$e"; else printf '%s' "$1" | tail -1; fi
}

# --- build ------------------------------------------------------------------
if only build; then
  bldout=$(swift build 2>&1)
  brc=$?
  bwarn=$(printf '%s\n' "$bldout" | grep -c 'warning:' || true)
  if [ "$brc" -eq 0 ]; then
    bdet="ok, ${bwarn} warning(s)"
  else
    bdet=$(first_error "$bldout")
  fi
  RUNN=$((RUNN + 1))
  step_add build "$brc" "$bdet"
else
  step_add build - "skipped (VIGIL_CHECK_ONLY)"
fi

# --- test -------------------------------------------------------------------
if ! only test; then
  step_add test - "skipped (--quick/VIGIL_CHECK_ONLY)"
elif [ "$QUICK" -eq 1 ]; then
  step_add test - "skipped (--quick)"
else
  if [ -n "${VIGIL_TEST_TRANSCRIPT:-}" ]; then
    # Seam for scripts/tests/testcount_test.sh: replay a captured
    # transcript so the count column is pinned offline. Never the
    # production path — the suite verdict stays with `swift test`.
    tstout=$(cat "$VIGIL_TEST_TRANSCRIPT" 2>&1)
    trc=$?
  else
    tstout=$(swift test 2>&1)
    trc=$?
  fi
  # Whole-run count: every executed case prints exactly one
  #   Test Case '-[Bundle.Suite case]' passed|failed (X seconds).
  # XCTest line, and swift-testing prints
  #   ✔ Test case() passed after X seconds. / ✘ Test case() failed after …
  # so both shapes are matched — a swift-testing-only run used to count 0
  # (the same silent under-report this row exists to prevent). swift-
  # testing issue lines (`✘ Test … recorded an issue …`) and the run
  # summary (`✔ Test run with N tests …`) match neither, by design: an
  # executed-but-failed case has exactly one `failed` line, the run
  # summary would double-count the run. The count is right for any number
  # of test targets either way. The old
  # `grep 'Executed N' | tail -1` kept a single per-target aggregate
  # (under-reported once a second target existed), and summing every
  # `Executed N tests` line double-counts (SwiftPM prints per-suite
  # aggregates *and* a per-target aggregate). A skipped case printed as
  # `skipped` is not an executed case and is not counted.
  tcount=$(printf '%s\n' "$tstout" | grep -cE "^Test Case '.*' (passed|failed)|^✔ Test .*\) passed after |^✘ Test .*\) failed after " || true)
  [ -n "$tcount" ] || tcount=0
  twarn=$(printf '%s\n' "$tstout" | grep -c 'warning:' || true)
  if [ "$trc" -eq 0 ]; then
    tdet="${tcount} test(s), ${twarn} warning(s)"
  else
    tdet=$(first_error "$tstout")
  fi
  RUNN=$((RUNN + 1))
  step_add test "$trc" "$tdet"
fi

# --- hygiene ----------------------------------------------------------------
if only hygiene; then
  hygout=$(bash "$SELF_DIR/hygiene.sh" . 2>&1)
  hrc=$?
  hviol=$(printf '%s\n' "$hygout" | grep -c 'FORBIDDEN' || true)
  if [ "$hrc" -eq 0 ]; then
    hdet="clean"
  else
    hdet="${hviol} violation(s) — see output above"
    printf '%s\n' "$hygout"
  fi
  RUNN=$((RUNN + 1))
  step_add hygiene "$hrc" "$hdet"
else
  step_add hygiene - "skipped (VIGIL_CHECK_ONLY)"
fi

# --- scrub: PR diff + local-config hosts -------------------------------------
if only scrub; then
  BASE_REF=${VIGIL_SCRUB_BASE:-origin/main}
  if ! git rev-parse --verify "$BASE_REF" >/dev/null 2>&1; then
    RUNN=$((RUNN + 1))
    step_add scrub 2 "no ${BASE_REF} — cannot scrub diff (fetch the base)"
  elif ! git rev-parse -q --verify HEAD >/dev/null 2>&1; then
    RUNN=$((RUNN + 1))
    step_add scrub 2 "no HEAD commit"
  else
    src=0
    sviol=""
    sbase=$(git merge-base "$BASE_REF" HEAD)
    # Added lines of the two-dot diff from the merge-base (never two-dot from
    # the moving base itself: that inverts other people's later work).
    added=$(git diff "$sbase" HEAD | grep '^+' | grep -v '^+++' || true)
    if [ -n "$added" ]; then
      while IFS=$(printf '\t') read -r nm pat ic; do
        [ -n "$nm" ] || continue
        if [ "$ic" = "1" ]; then
          hit=$(grep -Ei -e "$pat" <<<"$added" | head -1 || true)
        else
          hit=$(grep -E -e "$pat" <<<"$added" | head -1 || true)
        fi
        if [ -n "$hit" ]; then
          echo "scrub: FORBIDDEN [$nm] in diff vs ${BASE_REF}"
          sviol="${sviol}${sviol:+, }$nm"
          src=1
        fi
      done <<<"$("$SELF_DIR/hygiene.sh" --patterns)"
    fi
    # Local-config hosts: present -> fail, but never print the host value.
    # Reads REAL_VIGIL_CONFIG (the operator's config), never the sandbox
    # VIGIL_CONFIG the test step inherits — scrubbing hosts is the one
    # reason this script may look at the real file, and it only reads it.
    CFG=$REAL_VIGIL_CONFIG
    if [ -f "$CFG" ]; then
      idx=0
      for h in $(grep -E '^[[:space:]]*host[[:space:]]*=' "$CFG" | sed -E 's/.*"([^"]*)".*/\1/'); do
        idx=$((idx + 1))
        hitf=$(git ls-files | while IFS= read -r f; do
          [ -f "$f" ] && grep -lF -e "$h" "$f" 2>/dev/null
        done | head -1)
        hitd=$(printf '%s\n' "$added" | grep -F -e "$h" | head -1 || true)
        if [ -n "$hitf" ] || [ -n "$hitd" ]; then
          echo "scrub: local-config host #${idx} present in tracked files or diff (value withheld)"
          src=1
        fi
      done
    fi
    if [ "$src" -eq 0 ]; then
      sdet="diff + local hosts clean"
    else
      sdet="see lines above"
    fi
    RUNN=$((RUNN + 1))
    step_add scrub "$src" "$sdet"
  fi
else
  step_add scrub - "skipped (VIGIL_CHECK_ONLY)"
fi

# --- gates: the gate scripts' own harnesses -----------------------------------
# scripts/hygiene.sh and this script's test-counting carry the anti-leak
# guarantee, and their harnesses under scripts/tests/ used to be invoked
# by nothing: the gate could regress and fail open undetected. check.sh
# runs them, and the CI hygiene job invokes the same scripts directly.
if only gates; then
  if [ "${VIGIL_GATES_NESTED:-0}" = "1" ]; then
    # This check.sh is running inside a gate harness (one of them replays
    # check.sh per case). The harnesses are already executing one level
    # up — re-running them here is pure recursion. Internal seam, set by
    # this step and by checkonly_test.sh, not operator config.
    step_add gates - "skipped (nested check.sh inside a gate harness)"
  else
    grc=0
    for ht in hygiene_test.sh testcount_test.sh checkonly_test.sh; do
      if [ ! -f "$SELF_DIR/tests/$ht" ]; then
        echo "gates: missing harness scripts/tests/$ht"
        grc=1
        continue
      fi
      tout=$(VIGIL_GATES_NESTED=1 bash "$SELF_DIR/tests/$ht" 2>&1)
      trc=$?
      if [ "$trc" -ne 0 ]; then
        printf '%s\n' "$tout"
        echo "gates: $ht FAILED (rc=$trc)"
        grc=1
      fi
    done
    if [ "$grc" -eq 0 ]; then
      gdet="gate harnesses pass"
    else
      gdet="gate harness failure(s) — see output above"
    fi
    RUNN=$((RUNN + 1))
    step_add gates "$grc" "$gdet"
  fi
else
  step_add gates - "skipped (VIGIL_CHECK_ONLY)"
fi

# --- smoke (opt-in, expanded in Phase 2) -------------------------------------
if only smoke; then
  if [ "${VIGIL_STREAM_SMOKE:-0}" = "1" ]; then
    if [ -f "$SELF_DIR/teststream.sh" ]; then
      # `check`, NOT `status`: cmd_status is a human report and returns rc 0 no
      # matter what it finds, so a smoke step that read it could never fail.
      # cmd_check owns the verdict (rc 0 only when mediamtx + both publishers
      # are verified up) and names the missing component on stderr.
      mout=$(bash "$SELF_DIR/teststream.sh" check 2>&1)
      mrc=$?
      if [ "$mrc" -eq 0 ]; then
        mdet="test source up (full probe smoke lands with Phase 2)"
      else
        mdet=$(printf '%s\n' "$mout" | grep -v '^[[:space:]]*$' | tail -1)
        if [ -z "$mdet" ]; then
          mdet="test source down (teststream check printed nothing)"
        fi
        mdet="${mdet} (rc=${mrc})"
      fi
    else
      mrc=2
      mdet="VIGIL_STREAM_SMOKE=1 but scripts/teststream.sh is missing"
    fi
    RUNN=$((RUNN + 1))
    step_add smoke "$mrc" "$mdet"
  else
    step_add smoke - "skipped (set VIGIL_STREAM_SMOKE=1)"
  fi
else
  step_add smoke - "skipped (VIGIL_CHECK_ONLY)"
fi

# --- table ------------------------------------------------------------------
echo
printf '%-8s | %-2s | %s\n' "step" "rc" "detail"
echo '------- ---- ------'
total=${#NMS[@]}
j=0
failn=0
while [ "$j" -lt "$total" ]; do
  rc=${RCS[$j]}
  printf '%-8s | %-2s | %s\n' "${NMS[$j]}" "$rc" "${DTS[$j]}"
  if [ "$rc" != "-" ] && [ "$rc" != "0" ]; then
    failn=$((failn + 1))
  fi
  j=$((j + 1))
done

if [ "$failn" -gt 0 ]; then
  echo "check.sh: FAILED ($failn step(s))"
  exit 1
fi
if [ "$RUNN" -eq 0 ]; then
  # Every requested step got skipped (--quick covering the only selection,
  # an opt-in left off, or ONLY made of empty tokens): nothing was
  # verified, so nothing may be called green.
  why="VIGIL_CHECK_ONLY=${ONLY}"
  if [ "$QUICK" -eq 1 ]; then
    why="${why}, --quick"
  fi
  echo "check.sh: NOT green — no step ran (${why})" >&2
  exit 2
fi
echo "check.sh: all steps green"
exit 0
