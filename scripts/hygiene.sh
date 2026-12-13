#!/bin/bash
# Vigil hygiene gate.
#
# Scans the tracked files of a git repo (git ls-files) and commit messages for
# content that must never be committed to this public repo:
#   - RFC 1918 private addresses (10/8, 172.16/12, 192.168/16).
#     TEST-NET documentation ranges are the sanctioned placeholders and pass.
#   - a co-author trailer line
#   - an AI-attribution trailer line
#   - a PEM private-key header line
#   - in Tests/ only: a default-path guard construction (the bareguard
#     rule below) — tests must inject their state path, never inherit the
#     operator's
#
# Usage:   scripts/hygiene.sh [--patterns] [repo-dir]
# Env:     VIGIL_LOG_RANGE   git log rev-args whose commit messages are scanned
#                           IN ADDITION to the HEAD commit (empty = HEAD only).
#                           Split on whitespace, e.g. "origin/main..HEAD" or
#                           a single rev like "HEAD~1". Rev-args that do not
#                           resolve are a usage error: the gate names the
#                           range and exits 1 rather than skip its scan.
# Exit:    0 clean | 1 violation or usage error.
#
# Every forbidden pattern is assembled at runtime from fragments, so no
# tracked file — including this script and scripts/tests/hygiene_test.sh —
# ever contains a full forbidden string. The gate therefore never trips on
# itself: the hygiene CI job runs this exact scan over the whole repo.
#
# Dumps the assembled table ("<name>\t<pattern>\t<icase>") for reuse when
# called with --patterns; scripts/check.sh consumes it for the diff scrub.
#
# bash 3.2 (macOS default): no process substitution inside command
# substitution, no `|| { ...; continue; }`. Keep those out.

set -u

# --- pattern fragments (never spell a full forbidden string) ---------------
D='\.'            # literal dot in ERE — assembled, so greps never match here
N='[0-9]+'

RULE_NAMES="priv10 priv172 priv192 coauthor generated pem"

rule_pattern() {
  case $1 in
    priv10)    printf '10%s%s%s%s%s%s' "$D" "$N" "$D" "$N" "$D" "$N" ;;
    priv172)   printf '172%s(1[6-9]|2[0-9]|3[01])%s%s%s%s' "$D" "$D" "$N" "$D" "$N" ;;
    priv192)   printf '192%s168%s%s%s%s' "$D" "$D" "$N" "$D" "$N" ;;
    coauthor)  printf 'Co-aut'; printf 'hored-by:' ;;
    generated) printf 'Gener'; printf 'ated (with|by)' ;;
    pem)       printf -- '-----BEGIN '; printf '[^-]*PRIV'; printf 'ATE KEY-----' ;;
    *) return 2 ;;
  esac
}

# 0 = match case-insensitively (trailer rules), 1 = case-sensitive
rule_icase() {
  case $1 in
    coauthor|generated) return 0 ;;
    *) return 1 ;;
  esac
}

scan_text() { # scan_text <name> <text> -> 0 when the text contains a violation
  local pat hit
  pat=$(rule_pattern "$1") || return 1
  if rule_icase "$1"; then
    hit=$(grep -Ei -e "$pat" <<<"$2" || true)
  else
    hit=$(grep -E -e "$pat" <<<"$2" || true)
  fi
  [ -n "$hit" ]
}

# --- --patterns: dump the assembled table, then leave -----------------------
if [ "${1:-}" = "--patterns" ]; then
  for r in $RULE_NAMES; do
    pat=$(rule_pattern "$r")
    if rule_icase "$r"; then ic=1; else ic=0; fi
    printf '%s\t%s\t%s\n' "$r" "$pat" "$ic"
  done
  exit 0
fi

# --- scan a repo ------------------------------------------------------------
TARGET=${1:-.}

if ! cd "$TARGET" 2>/dev/null; then
  echo "hygiene: cannot enter directory: $TARGET" >&2
  exit 1
fi
if ! git rev-parse --git-dir >/dev/null 2>&1; then
  echo "hygiene: not a git repository: $TARGET" >&2
  exit 1
fi

fail=0

# Tracked files. Word-splitting over `git ls-files` is deliberate: repo paths
# here never carry spaces (POSIX-only layout); revisit with -z if that ends.
for f in $(git ls-files); do
  [ -f "$f" ] || continue
  if ! content=$(cat "$f" 2>/dev/null); then
    echo "hygiene: cannot read $f" >&2
    fail=1
    continue
  fi
  for r in $RULE_NAMES; do
    pat=$(rule_pattern "$r")
    if rule_icase "$r"; then
      ln=$(grep -Eni -e "$pat" <<<"$content" | head -1 | cut -d: -f1 || true)
    else
      ln=$(grep -En -e "$pat" <<<"$content" | head -1 | cut -d: -f1 || true)
    fi
    if [ -n "$ln" ]; then
      # Never echo the matched text: a violation may be a real host and this
      # output lands in public CI logs. Name the rule, file and line only.
      echo "hygiene: FORBIDDEN [$r] at $f:$ln"
      fail=1
    fi
  done
done

# --- test-state rule: no default-path guard construction under Tests/ --------
# A guard made without a fileURL resolves, at first use, to the operator's
# real lockout.json beside the config file; a test ending in a rejected
# credential writes a real device id there, and every later vigil run on
# that machine then refuses before the socket. CI stays green because a
# runner starts empty — the defect only bites the developer. Tests inject
# a path: VigilTestKit's LockoutGuard.scratch() for the ordinary case, an
# explicit defaultFileURL under a pinned VIGIL_CONFIG for the proof that
# the default path itself persists (LockoutGuardTests' two-process child).
# Tests/-scoped by design: Sources/ owns the default construction —
# LockoutGuard.shared is its one legitimate home.
# Pattern assembled from fragments, per this gate's own discipline.
BARE_GUARD='LockoutGuard''\(\)'
for f in $(git ls-files Tests/); do
  [ -f "$f" ] || continue
  ln=$(grep -En -e "$BARE_GUARD" "$f" | head -1 | cut -d: -f1 || true)
  if [ -n "$ln" ]; then
    # Name the rule, file and line only — same no-echo contract as above.
    echo "hygiene: FORBIDDEN [bareguard] at $f:$ln"
    fail=1
  fi
done

# Commit messages: HEAD always, plus an explicit range when given.
RANGE=${VIGIL_LOG_RANGE:-}
msgs=$(git log -1 --format=%B 2>/dev/null || true)
if [ -n "$RANGE" ]; then
  # Unquoted on purpose: a range is rev-args ("A..B", "A --not B").
  # If the rev-args do not resolve, the commit-message half of this gate
  # cannot run: name the range (never message bodies, never a match) and
  # fail loudly. Swallowing rc 128 here would print "hygiene: clean" off a
  # scan that silently skipped every commit message — a fail-open gate.
  if ! extra=$(git log --format=%B $RANGE 2>/dev/null); then
    echo "hygiene: cannot resolve VIGIL_LOG_RANGE: $RANGE" >&2
    exit 1
  fi
  msgs="${msgs}
${extra}"
fi
if [ -n "$msgs" ]; then
  for r in $RULE_NAMES; do
    if scan_text "$r" "$msgs"; then
      echo "hygiene: FORBIDDEN [$r] in commit message(s) of HEAD${RANGE:+ or $RANGE}"
      fail=1
    fi
  done
fi

if [ "$fail" -ne 0 ]; then
  echo "hygiene: FAILED"
  exit 1
fi
echo "hygiene: clean"
exit 0
