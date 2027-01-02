#!/bin/bash
# Harness for the check.sh VIGIL_CHECK_ONLY validation and the
# "no step ran is not green" verdict.
#
# The bug (audit finding 2.1): a typo in VIGIL_CHECK_ONLY matched no step,
# every row printed `skipped`, skipped rows were excluded from the fail
# count, and the battery printed "all steps green" with rc 0 — a merge
# gate reporting success off zero work. Now: an unknown name is a usage
# error (exit 2, bad token named, valid list printed), and a run in which
# no step executed exits 2 with no green verdict.
#
# Each case runs the REAL scripts/check.sh with VIGIL_CHECK_DIR pointing
# at a throwaway git repo under a mktemp root, so no case ever runs
# `swift build`/`swift test` for real — except the `all_token` case,
# which proves the token `all` passes validation by reaching steps that
# fail fast (battery rc 1, never rc 2). Nothing here needs a Swift
# toolchain: the all_token case asks only that the steps RUN and FAIL,
# which holds whether `swift build` dies on a missing manifest or on a
# missing `swift` binary. It asserts the build row carries a numeric rc
# so the case cannot pass off steps that never ran.
#
# Exit: 0 all cases pass | 1 any case fails.
#
# bash 3.2 (macOS default): no nested process substitution, no
# `|| { ...; continue; }`. Keep those out. This harness runs on
# ubuntu-latest in CI too — no BSD-only tool in here.

set -u

SELF_DIR=$(cd "$(dirname "$0")" && pwd)
CHECK="$SELF_DIR/../check.sh"

WORKROOT=$(mktemp -d)
trap 'rm -rf "$WORKROOT"' EXIT

passn=0
failn=0

new_repo() { # new_repo <case> -> fresh repo path with two clean commits
  d="$WORKROOT/$1"
  mkdir -p "$d"
  git -C "$d" init -q
  printf 'seed\n' >"$d/seed.txt"
  git -C "$d" add .
  git -C "$d" -c user.email=dev@example.com -c user.name=dev commit -qm seed
  printf 'more\n' >>"$d/seed.txt"
  git -C "$d" add .
  git -C "$d" -c user.email=dev@example.com -c user.name=dev commit -qm "second: clean"
  printf '%s' "$d"
}

# The rc travels inside the captured text: the same subshell that ran
# check.sh prints it, and it is split back off afterwards. (A plain $( )
# loses it; an outer echo $? after a capture is a different $?.)
run_check() { # run_check <ONLY> <dir> [check.sh args...] -> sets RC, OUT
  local captured
  captured=$(VIGIL_CHECK_ONLY="$1" VIGIL_CHECK_DIR="$2" \
             VIGIL_CONFIG="$WORKROOT/cfg.toml" \
             bash "$CHECK" "${@:3}" 2>&1
             printf 'RC=%s' "$?")
  RC=${captured##*RC=}
  OUT=${captured%$'\n'RC=*}
}

assert_rc() { # assert_rc <case> <want-rc>
  if [ "$RC" = "$2" ]; then
    printf 'PASS %-22s rc=%s\n' "$1" "$RC"
    passn=$((passn + 1))
  else
    printf 'FAIL %-22s want rc=%s got rc=%s\n' "$1" "$2" "$RC"
    printf '%s\n' "$OUT"
    failn=$((failn + 1))
  fi
}

assert_absent() { # assert_absent <case> <pattern>
  if printf '%s\n' "$OUT" | grep -q "$2"; then
    printf 'FAIL %-22s pattern present: %s\n' "$1" "$2"
    failn=$((failn + 1))
  else
    printf 'PASS %-22s no "%s"\n' "$1" "$2"
    passn=$((passn + 1))
  fi
}

assert_present() { # assert_present <case> <pattern>
  if printf '%s\n' "$OUT" | grep -q "$2"; then
    printf 'PASS %-22s pattern present: %s\n' "$1" "$2"
    passn=$((passn + 1))
  else
    printf 'FAIL %-22s pattern absent: %s\n' "$1" "$2"
    printf '%s\n' "$OUT"
    failn=$((failn + 1))
  fi
}

d_ok=$(new_repo clean)
d_quick=$(new_repo quick)
d_empty="$WORKROOT/no_package"
mkdir -p "$d_empty"

# --- the executed finding, verbatim: a typo ran nothing, said green ----------
# 1. typo: usage error 2, never the green verdict
run_check buld "$d_ok"
assert_rc typo_rejected 2
assert_absent typo_not_green "all steps green"
assert_present typo_names_token "buld"
for nm in all build test hygiene scrub smoke gates; do
  assert_present "typo_lists_$nm" "$nm"
done

# 2. a typo mixed with a valid name is still rejected — and nothing runs
run_check "hygiene,typo" "$d_ok"
assert_rc mixed_typo_rejected 2
assert_absent mixed_nothing_ran "hygiene  | 0"

# 3. step names are case-sensitive: Build is not build
run_check "Build" "$d_ok"
assert_rc case_sensitive_rejected 2

# --- no step ran at all -> not green ------------------------------------------
# 4. smoke is a real name but only executes under VIGIL_STREAM_SMOKE=1:
#    a run that requests only smoke, without the switch, executed nothing
run_check "smoke" "$d_ok"
assert_rc smoke_without_switch_rc 2
assert_absent smoke_not_green "all steps green"

# 5. ONLY=test with --quick: the one requested step is skipped -> nothing ran
run_check "test" "$d_quick" --quick
assert_rc quick_test_none_ran 2
assert_absent quick_test_not_green "all steps green"

# 6. a ONLY of just a comma requests no step at all
run_check "," "$d_ok"
assert_rc comma_only_none_ran 2

# --- positive controls: valid selections still work ----------------------------
# 7. single valid step: hygiene over a clean throwaway repo -> green, rc 0
run_check "hygiene" "$d_ok"
assert_rc single_step_green 0
assert_present single_step_verdict "all steps green"

# 8. two valid steps incl. scrub against HEAD~1 as base
SCRUB_OUT=$(VIGIL_CHECK_ONLY="hygiene,scrub" VIGIL_CHECK_DIR="$d_ok" \
            VIGIL_SCRUB_BASE=HEAD~1 VIGIL_CONFIG="$WORKROOT/cfg.toml" \
            bash "$CHECK" 2>&1); SCRUB_RC=$?
if [ "$SCRUB_RC" = "0" ] && printf '%s\n' "$SCRUB_OUT" | grep -q "all steps green"; then
  printf 'PASS %-22s rc=0, green\n' "two_steps_green"
  passn=$((passn + 1))
else
  printf 'FAIL %-22s rc=%s\n' "two_steps_green" "$SCRUB_RC"
  printf '%s\n' "$SCRUB_OUT"
  failn=$((failn + 1))
fi

# 9. trailing comma is tolerated (empty tokens are no step, not an error)
run_check "hygiene," "$d_ok"
assert_rc trailing_comma_ok 0

# 10. the token `all` is valid: in a dir with no package and no git the
#     steps RUN and fail fast — battery rc 1 (a failed step), never rc 2
#     (a refused name). Proves validation does not reject the default.
#     VIGIL_GATES_NESTED=1: this inner battery would otherwise reach its
#     own gates step and relaunch this very harness (recursion guard,
#     honoured by check.sh's gates step).
ALL_OUT=$(VIGIL_CHECK_ONLY=all VIGIL_CHECK_DIR="$d_empty" \
          VIGIL_GATES_NESTED=1 VIGIL_CONFIG="$WORKROOT/cfg.toml" \
          bash "$CHECK" 2>&1); ALL_RC=$?
if [ "$ALL_RC" = "1" ] && ! printf '%s\n' "$ALL_OUT" | grep -q "unknown step"; then
  printf 'PASS %-22s rc=1, no usage refusal\n' "all_token_passes"
  passn=$((passn + 1))
else
  printf 'FAIL %-22s rc=%s\n' "all_token_passes" "$ALL_RC"
  printf '%s\n' "$ALL_OUT"
  failn=$((failn + 1))
fi

# The rc alone does not prove work happened, and this case is the one place
# a toolchain may or may not exist: a run with no Swift at all still reaches
# the steps, so the build row must carry a numeric rc — a build failure code
# where `swift` is installed (macOS), 127 where it is not (ubuntu-latest).
# A `-` there would mean the step was skipped and rc 1 would be a verdict off
# zero executed work — the exact fail-open this harness exists to prevent.
if printf '%s\n' "$ALL_OUT" | grep -qE '^build +\| +[0-9]'; then
  printf 'PASS %-22s build row has a numeric rc\n' "all_token_steps_ran"
  passn=$((passn + 1))
else
  printf 'FAIL %-22s build row shows no rc — no step executed\n' "all_token_steps_ran"
  printf '%s\n' "$ALL_OUT"
  failn=$((failn + 1))
fi

# --- floor: a harness that ran fewer cases is not a pass -----------------------
# Cases above run top to bottom with no loop: if one dies silently (a helper
# that exits, an early return, a deleted block), everything after it is simply
# gone and the summary would read green off the survivors. The floor is the
# case count as written — adding cases never breaks it, losing them does.
EXPECT_MIN=24
ran=$((passn + failn))
if [ "$ran" -lt "$EXPECT_MIN" ]; then
  printf 'FAIL %-22s ran=%s want>=%s — cases are missing, not passing\n' \
    "case_floor" "$ran" "$EXPECT_MIN"
  failn=$((failn + 1))
fi

# --- summary -------------------------------------------------------------------
printf 'checkonly_test: %d/%d passed\n' "$passn" "$((passn + failn))"
if [ "$failn" -gt 0 ]; then
  echo "checkonly_test: FAILED"
  exit 1
fi
exit 0
