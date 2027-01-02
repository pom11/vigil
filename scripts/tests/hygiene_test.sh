#!/bin/bash
# Harness for scripts/hygiene.sh and the scripts/check.sh diff scrub.
#
# Builds throwaway git repos under a mktemp root, plants one fixture per
# case, and asserts the gate's exit code. Negative cases: a private address
# from each RFC 1918 range, a co-author trailer line, an AI-attribution
# trailer line, a PEM private-key header. Positive control: the three
# TEST-NET addresses must pass.
#
# Every forbidden string is assembled at runtime from fragments, so this
# tracked file never contains a full forbidden string and the hygiene gate
# never trips on its own test.
#
# Exit: 0 all cases pass | 1 any case fails.
#
# bash 3.2 (macOS default): no nested process substitution, no
# `|| { ...; continue; }`. Keep those out.

set -u

SELF_DIR=$(cd "$(dirname "$0")" && pwd)
HYGIENE="$SELF_DIR/../hygiene.sh"
CHECK="$SELF_DIR/../check.sh"

WORKROOT=$(mktemp -d)
trap 'rm -rf "$WORKROOT"' EXIT

passn=0
failn=0

new_repo() { # new_repo <case> -> prints a fresh repo path with one clean commit
  d="$WORKROOT/$1"
  mkdir -p "$d"
  git -C "$d" init -q
  printf 'seed\n' >"$d/seed.txt"
  git -C "$d" add .
  commit_repo "$d" seed
  printf '%s' "$d"
}

commit_repo() { # commit_repo <dir> <msg>
  git -C "$1" -c user.email=dev@example.com -c user.name=dev commit -qm "$2"
}

add_and_commit() { # add_and_commit <dir> <file> <line>
  printf '%s\n' "$3" >"$1/$2"
  git -C "$1" add .
  commit_repo "$1" "add $2"
}

run_hygiene() { # run_hygiene <dir> -> prints hygiene.sh exit code
  bash "$HYGIENE" "$1" >/dev/null 2>&1
  printf '%s' "$?"
}

expect_rc() { # expect_rc <case> <want> <got>
  if [ "$2" = "$3" ]; then
    printf 'PASS %-22s rc=%s\n' "$1" "$3"
    passn=$((passn + 1))
  else
    printf 'FAIL %-22s want rc=%s got rc=%s\n' "$1" "$2" "$3"
    failn=$((failn + 1))
  fi
}

# --- assembled forbidden strings (runtime-only) ------------------------------
ADDR_10="10"".""6"".""7"".""8"
ADDR_172="172"".""16"".""0"".""1"
ADDR_192="192"".""168"".""1"".""50"
TRAIL_CA="Co-aut""hored-by: Bot <bot@example.com>"
TRAIL_GEN="Gene""rated with Vigil Harness v1"
PEM_HDR="-----BEGIN ""RSA PRIVATE KEY""-----"
# sanctioned placeholders (must pass)
TN_A="192"".""0"".""2"".""10"
TN_B="198"".""51"".""100"".""7"
TN_C="203"".""0"".""113"".""200"
# fictional placeholder host for the local-config scrub case (not an address)
LOCAL_HOST="cam""-01.example""net"

# --- negative cases: one per forbidden class ---------------------------------
d=$(new_repo priv10)
add_and_commit "$d" leak.txt "gateway $ADDR_10"
expect_rc "file_private_10" 1 "$(run_hygiene "$d")"

d=$(new_repo priv172)
add_and_commit "$d" leak.txt "gateway $ADDR_172"
expect_rc "file_private_172" 1 "$(run_hygiene "$d")"

d=$(new_repo priv192)
add_and_commit "$d" leak.txt "gateway $ADDR_192"
expect_rc "file_private_192" 1 "$(run_hygiene "$d")"

d=$(new_repo coauthor)
add_and_commit "$d" notes.md "$TRAIL_CA"
expect_rc "file_coauthor" 1 "$(run_hygiene "$d")"

d=$(new_repo generated)
add_and_commit "$d" notes.md "$TRAIL_GEN"
expect_rc "file_generated" 1 "$(run_hygiene "$d")"

d=$(new_repo pem)
add_and_commit "$d" key.pem "$PEM_HDR"
expect_rc "file_pem" 1 "$(run_hygiene "$d")"

# --- positive control: TEST-NET must pass -------------------------------------
d=$(new_repo testnet)
add_and_commit "$d" fixtures.md "device A: $TN_A"
add_and_commit "$d" fixtures2.md "device B: $TN_B, device C: $TN_C"
expect_rc "file_testnet_ok" 0 "$(run_hygiene "$d")"

# --- commit-message range ------------------------------------------------------
# First commit carries the trailer, second is clean: a range covering only the
# second must pass (range is honoured), a range covering the first must fail.
d="$WORKROOT/logrange"
mkdir -p "$d"
git -C "$d" init -q
printf 'seed\n' >"$d/seed.txt"
git -C "$d" add .
commit_repo "$d" "initial $TRAIL_CA"
printf 'more\n' >>"$d/seed.txt"
git -C "$d" add .
commit_repo "$d" "second: clean message"
got=$(VIGIL_LOG_RANGE="HEAD~1" bash "$HYGIENE" "$d" >/dev/null 2>&1; printf '%s' "$?")
expect_rc "logrange_covers_first" 1 "$got"
got=$(VIGIL_LOG_RANGE="HEAD~1..HEAD" bash "$HYGIENE" "$d" >/dev/null 2>&1; printf '%s' "$?")
expect_rc "logrange_only_second" 0 "$got"
# A range whose rev-args do not resolve (a fresh repo has no origin remote)
# must fail loudly: the old `|| true` returned rc 0 with the commit scan
# never run — the gate reporting success while having skipped half its job.
got=$(VIGIL_LOG_RANGE="origin/main..HEAD" bash "$HYGIENE" "$d" >/dev/null 2>&1; printf '%s' "$?")
expect_rc "logrange_bogus_ref" 1 "$got"

# --- bareguard rule: Tests/ may not construct the default guard ---------------
# Assembled at runtime like every other fixture here: this tracked file must
# never contain the full call the rule hunts, so a future widening of the
# rule to all tracked files still cannot trip on the harness itself.
GUARD_BARE='let gate = LockoutGuard''()'
GUARD_OK='let gate = LockoutGuard.scrat''ch()'
GUARD_SRC='public static let shared = LockoutGuard''()'

d=$(new_repo bareguard_bad)
mkdir -p "$d/Tests"
add_and_commit "$d" Tests/G.swift "$GUARD_BARE"
expect_rc "bareguard_tests_file" 1 "$(run_hygiene "$d")"

d=$(new_repo bareguard_scratch_ok)
mkdir -p "$d/Tests"
add_and_commit "$d" Tests/G.swift "$GUARD_OK"
expect_rc "bareguard_scratch_ok" 0 "$(run_hygiene "$d")"

# Path-scoping proof: the same construction under Sources/ is legitimate
# (that is where the shared default guard lives) and must pass.
d=$(new_repo bareguard_sources_ok)
mkdir -p "$d/Sources"
add_and_commit "$d" Sources/G.swift "$GUARD_SRC"
expect_rc "bareguard_sources_ok" 0 "$(run_hygiene "$d")"

# --- check.sh scrub: forbidden string arriving in the diff ---------------------
d=$(new_repo scrub_add)
add_and_commit "$d" leak.txt "endpoint $ADDR_192"
got=$(VIGIL_CHECK_ONLY=scrub VIGIL_CHECK_DIR="$d" VIGIL_SCRUB_BASE=HEAD~1 \
  bash "$CHECK" >/dev/null 2>&1; printf '%s' "$?")
expect_rc "scrub_diff_added" 1 "$got"

# --- check.sh scrub: local-config host present -> fail, value withheld ---------
d=$(new_repo scrub_host)
add_and_commit "$d" device.txt "front gate device at $LOCAL_HOST"
CFG="$WORKROOT/cfg.toml"
printf '[[devices]]\nhost = "%s"\n' "$LOCAL_HOST" >"$CFG"
out=$(VIGIL_CHECK_ONLY=scrub VIGIL_CHECK_DIR="$d" VIGIL_SCRUB_BASE=HEAD~1 \
  VIGIL_CONFIG="$CFG" bash "$CHECK" 2>&1; printf 'RC=%s' "$?")
rc=${out##*RC=}
body=${out%RC=*}
if [ "$rc" = "1" ] && ! printf '%s' "$body" | grep -qF "$LOCAL_HOST"; then
  printf 'PASS %-22s rc=1, host value withheld\n' "scrub_local_host"
  passn=$((passn + 1))
else
  printf 'FAIL %-22s rc=%s, leak=%s\n' "scrub_local_host" "$rc" \
    "$(printf '%s' "$body" | grep -qF "$LOCAL_HOST" && printf yes || printf no)"
  failn=$((failn + 1))
fi

# --- check.sh scrub control: clean diff, host absent -> 0 -----------------------
d=$(new_repo scrub_ok)
add_and_commit "$d" ok.txt "device at $TN_A"
got=$(VIGIL_CHECK_ONLY=scrub VIGIL_CHECK_DIR="$d" VIGIL_SCRUB_BASE=HEAD~1 \
  VIGIL_CONFIG="$CFG" bash "$CHECK" >/dev/null 2>&1; printf '%s' "$?")
expect_rc "scrub_control_ok" 0 "$got"

# --- floor: a harness that ran fewer cases is not a pass -----------------------
# Cases above run top to bottom with no loop: if one dies silently (a helper
# that exits, an early return, a deleted block), everything after it is simply
# gone and the summary would read green off the survivors. The floor is the
# case count as written — adding cases never breaks it, losing them does.
EXPECT_MIN=16
ran=$((passn + failn))
if [ "$ran" -lt "$EXPECT_MIN" ]; then
  printf 'FAIL %-22s ran=%s want>=%s — cases are missing, not passing\n' \
    "case_floor" "$ran" "$EXPECT_MIN"
  failn=$((failn + 1))
fi

# --- summary -------------------------------------------------------------------
printf 'hygiene_test: %d/%d passed\n' "$passn" "$((passn + failn))"
if [ "$failn" -gt 0 ]; then
  echo "hygiene_test: FAILED"
  exit 1
fi
exit 0
