#!/bin/bash
# Harness for the check.sh `test` row counting.
#
# The `test` row must report the WHOLE run. The old logic kept the last
# `Executed N tests` line, so with two test targets it printed one
# target's total (reported 1 where the suite ran 4). The count now comes
# from the per-case `Test Case '...' passed|failed` lines — exactly one
# per executed case, whatever the number of test targets.
#
# Each case replays a transcript fixture through the REAL test step via
# VIGIL_TEST_TRANSCRIPT (no `swift test` is invoked) and asserts the
# count printed in the table row. Fixtures mimic SwiftPM's XCTest
# reporting: per-suite blocks, per-target `Test Suite 'All tests'`
# aggregates and indented `Executed N tests` lines — the exact shape
# that broke `tail -1` and would also break a naive sum of Executed
# lines (suite totals + target totals would double-count).
#
# fixtures/swiftpm_two_targets.txt is a real `swift test` capture
# (path-bearing lines dropped), pinning the synthetic shape to reality.
#
# Exit: 0 all cases pass | 1 any case fails.
#
# bash 3.2 (macOS default): no nested process substitution, no
# `|| { ...; continue; }`. Keep those out.

set -u

SELF_DIR=$(cd "$(dirname "$0")" && pwd)
CHECK="$SELF_DIR/../check.sh"
FIX="$SELF_DIR/fixtures"

passn=0
failn=0

reported_count() { # reported_count <transcript> -> prints "<rc> <count>" from the test row
  local row
  row=$(VIGIL_CHECK_ONLY=test VIGIL_TEST_TRANSCRIPT="$1" bash "$CHECK" 2>/dev/null \
        | grep -E '^test ' || true)
  # row: "test     | 0  | 4 test(s), 0 warning(s)"
  rc=$(printf '%s\n' "$row" | awk -F'|' '{gsub(/ /,"",$2); print $2}')
  n=$(printf '%s\n' "$row" | awk -F'|' '{sub(/^ +/,"",$3); split($3,a," "); print a[1]}')
  printf '%s %s' "$rc" "$n"
}

expect_count() { # expect_count <case> <want-count> <transcript>
  got=$(reported_count "$3")
  want_rc=0
  got_rc=${got% *}
  got_n=${got##* }
  if [ "$got_rc" != "$want_rc" ]; then
    printf 'FAIL %-22s step rc want=%s got=%s\n' "$1" "$want_rc" "$got_rc"
    failn=$((failn + 1))
  elif [ "$2" = "$got_n" ]; then
    printf 'PASS %-22s count=%s\n' "$1" "$got_n"
    passn=$((passn + 1))
  else
    printf 'FAIL %-22s count want=%s got=%s\n' "$1" "$2" "$got_n"
    failn=$((failn + 1))
  fi
}

# --- synthetic transcripts ----------------------------------------------------
# target_block <bundle> <suite> <n-cases> -> one per-target SwiftPM block:
# n case result lines, a suite aggregate, a bundle aggregate and an
# `All tests` aggregate, each followed by its indented `Executed N` line.
target_block() {
  bundle=$1; suite=$2; n=$3
  i=1
  echo "Test Suite 'All tests' started at 2026-12-12 10:00:00.000 +0200."
  echo "Test Suite '$bundle' started at 2026-12-12 10:00:00.001 +0200."
  echo "Test Suite '$suite' started at 2026-12-12 10:00:00.002 +0200."
  while [ "$i" -le "$n" ]; do
    echo "Test Case '-[$bundle.$suite case$i]' started at 2026-12-12 10:00:00.003 +0200."
    echo "Test Case '-[$bundle.$suite case$i]' passed (0.00$i seconds)."
    i=$((i + 1))
  done
  echo "Test Suite '$suite' passed at 2026-12-12 10:00:00.010 +0200."
  printf "\t Executed %d tests, with 0 failures (0 unexpected) in 0.01 (0.01) seconds\n" "$n"
  echo "Test Suite '$bundle' passed at 2026-12-12 10:00:00.011 +0200."
  printf "\t Executed %d tests, with 0 failures (0 unexpected) in 0.01 (0.01) seconds\n" "$n"
  echo "Test Suite 'All tests' passed at 2026-12-12 10:00:00.012 +0200."
  printf "\t Executed %d tests, with 0 failures (0 unexpected) in 0.01 (0.01) seconds\n" "$n"
}

WORKROOT=$(mktemp -d)
trap 'rm -rf "$WORKROOT"' EXIT

# one target, 1 case (the pre-0.3 shape — the old logic coincidentally OK)
f1="$WORKROOT/one_target.txt"
{ target_block T1Tests SuiteA 1; } >"$f1"
expect_count one_target_1 1 "$f1"

# two targets, 3 + 1 cases (today's real shape; the old tail -1 printed 1)
f2="$WORKROOT/two_targets.txt"
{ target_block T2Tests SuiteA 3; target_block T2Tests SuiteB 1; } >"$f2"
expect_count two_targets_4 4 "$f2"

# three targets, 2 + 3 + 4 cases (must not silently revert to one target;
# the old tail -1 would print 4, a naive sum of Executed lines would print 36)
f3="$WORKROOT/three_targets.txt"
{ target_block T3Tests SuiteA 2; target_block T3Tests SuiteB 3; target_block T3Tests SuiteC 4; } >"$f3"
expect_count three_targets_9 9 "$f3"

# a failed case was still executed and must be counted
ff="$WORKROOT/one_failed.txt"
{
  echo "Test Suite 'All tests' started at 2026-12-12 10:00:00.000 +0200."
  echo "Test Case '-[TTests.SuiteA ok]' passed (0.001 seconds)."
  echo "Test Case '-[TTests.SuiteA bad]' failed (0.002 seconds)."
  echo "Test Case '-[TTests.SuiteA skipped]' skipped (0.000 seconds)."
  printf "\t Executed 2 tests, with 1 failure (0 unexpected) in 0.003 (0.003) seconds\n"
} >"$ff"
expect_count failed_case_counted 2 "$ff"

# a transcript with no executed cases (build-only / zero tests)
fz="$WORKROOT/no_cases.txt"
echo "Build complete! (0.50 seconds)" >"$fz"
expect_count no_case_lines_0 0 "$fz"

# --- captured real transcripts --------------------------------------------------
if [ -f "$FIX/swiftpm_two_targets.txt" ]; then
  expect_count captured_real_run 4 "$FIX/swiftpm_two_targets.txt"
else
  printf 'FAIL %-22s missing %s\n' "captured_real_run" "$FIX/swiftpm_two_targets.txt"
  failn=$((failn + 1))
fi

# swift-testing output is a DIFFERENT shape: per-case lines are
#   ✔ Test <name>() passed after X seconds.   (pass)
#   ✘ Test <name>() failed after X seconds with N issue(s).   (fail)
# — no `Test Case '...'` lines at all, so an XCTest-only count reports
# 0 for a swift-testing run: the silent under-report this row exists to
# prevent. The fixture pairs 2 real swift-testing lines (captured; the
# `recorded an issue` detail line and the run-summary line kept to prove
# neither inflates the count) with 4 XCTest cases: 4 + 2 = 6.
if [ -f "$FIX/swiftpm_xctest_plus_swifttesting.txt" ]; then
  expect_count swifttesting_counted 6 "$FIX/swiftpm_xctest_plus_swifttesting.txt"
else
  printf 'FAIL %-22s missing %s\n' "swifttesting_counted" "$FIX/swiftpm_xctest_plus_swifttesting.txt"
  failn=$((failn + 1))
fi

# --- floor: a harness that ran fewer cases is not a pass -----------------------
# Cases above run top to bottom with no loop: if one dies silently (a helper
# that exits, an early return, a deleted block), everything after it is simply
# gone and the summary would read green off the survivors. The floor is the
# case count as written — adding cases never breaks it, losing them does.
EXPECT_MIN=7
ran=$((passn + failn))
if [ "$ran" -lt "$EXPECT_MIN" ]; then
  printf 'FAIL %-22s ran=%s want>=%s — cases are missing, not passing\n' \
    "case_floor" "$ran" "$EXPECT_MIN"
  failn=$((failn + 1))
fi

# --- summary ---------------------------------------------------------------------
printf 'testcount_test: %d/%d passed\n' "$passn" "$((passn + failn))"
if [ "$failn" -gt 0 ]; then
  echo "testcount_test: FAILED"
  exit 1
fi
exit 0
