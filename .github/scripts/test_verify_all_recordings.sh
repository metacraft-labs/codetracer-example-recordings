#!/usr/bin/env bash
# Tests for the counter line `verify-all-recordings.sh` prints.
#
# Usage:
#   test_verify_all_recordings.sh
#
# The `verify-recordings` job runs `verify-all-recordings.sh`, and CI audits
# read its `TEST-COUNTS: executed=N passed=N failed=N skipped=N` line to know
# what the green job checked. Each case below builds a throwaway git
# repository holding copies of `verify-all-recordings.sh` and
# `verify-recordings.sh`, commits small `.ct` files, runs the script, and
# compares the counter line and the exit status with what the case expects.
#
# Mocks: the four tools (`ct-print`, `ct-credential-scan`, `ct-member-names`,
# `codetracer_trace_util`) are shell stand-ins that decide by file name. This
# is justified because the unit under test is the script's tallying of the
# tools' verdicts, not the readers: the real readers would need valid CTFS
# containers for the passing cases and hand-built corrupt ones for the failing
# cases, and the `verify-recordings` workflow already runs the real readers
# over every committed recording in the step after this test. The `.ct` files
# carry the real header bytes `verify-recordings.sh` reads itself (container
# version at byte 5, `meta.dat` schema after `CTMD`), so its own checks run
# unmocked.
#
# A file name containing `bad` is refused by `ct-print`; `worse` is refused by
# both readers, but not for its container version; `old` is refused by both
# readers for its container version, as a listed file must be; `open` opens
# with both readers, so listing it is a failure. A path under a `broken/`
# directory is refused by the Rust reader, which is how an rr trace folder's
# `trace.ct` (always named so) is made to fail. Prints one line per
# case and a `TEST-COUNTS:` line for the cases, and exits non-zero if any case
# fails.

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

TOOLS="$WORK/tools"
mkdir -p "$TOOLS"
cat >"$TOOLS/ct-print" <<'EOF'
#!/usr/bin/env bash
f="${*: -1}"
case "$(basename "$f")" in
  *old*) echo "error: CTFS container version 3 is not supported"; exit 1 ;;
  *bad* | *worse*) echo "error: corrupt steps.dat"; exit 1 ;;
esac
echo "summary of $f"
EOF
cat >"$TOOLS/codetracer_trace_util" <<'EOF'
#!/usr/bin/env bash
case "$(basename "$2")" in
  *old*) echo "error: unsupported CTFS container version 3"; exit 1 ;;
  *worse*) echo "error: corrupt calls.dat"; exit 1 ;;
esac
case "$2" in
  */broken/*) echo "error: corrupt paths.dat"; exit 1 ;;
esac
echo "verified $2"
EOF
printf '#!/usr/bin/env bash\nexit 0\n' >"$TOOLS/ct-credential-scan"
printf '#!/usr/bin/env bash\necho "all members storable"\n' >"$TOOLS/ct-member-names"
chmod +x "$TOOLS"/*

# A file that passes `verify-recordings.sh`'s own byte checks: container
# version 5 at byte 5, and `meta.dat` schema 7 (u16 little-endian) after the
# first `CTMD` magic.
write_ct() {
  mkdir -p "$(dirname "$1")"
  printf 'CTFS\001\005\000\000CTMD\007\000payload' >"$1"
}

# new_repo <name>: a fresh repository holding the scripts under test and an
# empty exceptions list. Prints its path.
new_repo() {
  local repo="$WORK/$1"
  mkdir -p "$repo/.github/scripts"
  cp "$HERE/verify-all-recordings.sh" "$HERE/verify-recordings.sh" "$repo/.github/scripts/"
  printf '# Format: <path><TAB><reason>\n' >"$repo/.github/recordings-not-yet-readable.txt"
  git -C "$repo" init -q
  printf '%s\n' "$repo"
}

commit_all() {
  git -C "$1" add -A
  git -C "$1" -c user.name=test -c user.email=test@example.invalid -c commit.gpgsign=false \
    commit -q -m fixture
}

cases=0
case_failures=0
check() {
  local name="$1" repo="$2" want_counts="$3" want_rc="$4" want_line="${5:-}"
  shift 5
  local out rc counts
  out="$(cd "$repo" && bash .github/scripts/verify-all-recordings.sh "$@" \
    "$TOOLS/ct-print" "$TOOLS/ct-credential-scan" "$TOOLS/ct-member-names" "$TOOLS/codetracer_trace_util" 2>&1)"
  rc=$?
  counts="$(printf '%s\n' "$out" | grep -c '^TEST-COUNTS: ' || true)"
  local line
  line="$(printf '%s\n' "$out" | grep '^TEST-COUNTS: ' | head -1)"
  cases=$((cases + 1))
  local problem=""
  if [ "$counts" -ne 1 ]; then
    problem="printed $counts TEST-COUNTS lines, want 1"
  elif [ "$line" != "TEST-COUNTS: $want_counts" ]; then
    problem="printed '$line', want 'TEST-COUNTS: $want_counts'"
  elif [ "$rc" -ne "$want_rc" ]; then
    problem="exit $rc, want $want_rc"
  elif [ -n "$want_line" ] && ! printf '%s\n' "$out" | grep -qF -- "$want_line"; then
    problem="no line containing '$want_line'"
  fi
  if [ -n "$problem" ]; then
    echo "FAIL $name: $problem"
    # Renamed so a CI audit does not count the inner script's line as well.
    printf '%s\n' "$out" | sed -e 's/TEST-COUNTS:/inner counts:/' -e 's/^/       /'
    case_failures=$((case_failures + 1))
  else
    echo "OK   $name"
  fi
}

# Every recording opens: each is one executed, passed check.
r="$(new_repo all-pass)"
write_ct "$r/a/one.ct"
write_ct "$r/b/two.ct"
commit_all "$r"
check "every recording opens" "$r" "executed=2 passed=2 failed=0 skipped=0" 0 ""

# A recording one reader refuses is counted failed, and the others passed.
r="$(new_repo one-fails)"
write_ct "$r/a/one.ct"
write_ct "$r/a/bad.ct"
write_ct "$r/a/three.ct"
commit_all "$r"
check "a refused recording is counted failed" "$r" "executed=3 passed=2 failed=1 skipped=0" 1 "FAIL a/bad.ct"

# A listed file refused as listed is skipped, with its reason on a SKIP line.
r="$(new_repo listed-refused)"
write_ct "$r/a/one.ct"
write_ct "$r/a/old.ct"
printf 'a/old.ct\tcontainer v3, re-record on its host\n' >>"$r/.github/recordings-not-yet-readable.txt"
commit_all "$r"
check "a listed refusal is counted skipped" "$r" "executed=1 passed=1 failed=0 skipped=1" 0 \
  "SKIP: a/old.ct: not yet readable (container v3, re-record on its host)"

# A listed file that opens is a failure, not a skip.
r="$(new_repo listed-opens)"
write_ct "$r/a/one.ct"
write_ct "$r/a/open.ct"
printf 'a/open.ct\tcontainer v3\n' >>"$r/.github/recordings-not-yet-readable.txt"
commit_all "$r"
check "a listed file that opens is counted failed" "$r" "executed=2 passed=1 failed=1 skipped=0" 1 "FAIL a/open.ct"

# A listed file that is not committed is a failed check.
r="$(new_repo listed-missing)"
write_ct "$r/a/one.ct"
printf 'a/gone.ct\tcontainer v3\n' >>"$r/.github/recordings-not-yet-readable.txt"
commit_all "$r"
check "a listed file that is not committed is counted failed" "$r" "executed=2 passed=1 failed=1 skipped=0" 1 "FAIL a/gone.ct"

# A listed file refused for another reason than its container version is a
# failure, not a skip.
r="$(new_repo listed-refused-otherwise)"
write_ct "$r/a/one.ct"
write_ct "$r/a/worse.ct"
printf 'a/worse.ct\tcontainer v3\n' >>"$r/.github/recordings-not-yet-readable.txt"
commit_all "$r"
check "a listed file refused otherwise is counted failed" "$r" "executed=2 passed=1 failed=1 skipped=0" 1 \
  "FAIL a/worse.ct: listed as unreadable for its container version (container v3), but refused otherwise"

# An rr trace folder's metadata container is checked with the Rust reader and
# counted like any other recording.
r="$(new_repo rr-meta)"
write_ct "$r/a/one.ct"
write_ct "$r/c/flow/trace.ct"
mkdir -p "$r/c/flow/rr"
echo events >"$r/c/flow/rr/events"
commit_all "$r"
check "an rr trace folder's metadata container is counted" "$r" "executed=2 passed=2 failed=0 skipped=0" 0 \
  "OK   c/flow/trace.ct: rr trace folder metadata"

# An rr trace folder's metadata container the Rust reader refuses is counted
# failed.
r="$(new_repo rr-meta-fails)"
write_ct "$r/a/one.ct"
write_ct "$r/c/broken/trace.ct"
mkdir -p "$r/c/broken/rr"
echo events >"$r/c/broken/rr/events"
commit_all "$r"
check "a refused rr trace folder's metadata container is counted failed" "$r" \
  "executed=2 passed=1 failed=1 skipped=0" 1 "FAIL c/broken/trace.ct (rr trace folder metadata)"

# --index counts what is staged, not the working tree: the staged copy of
# `staged.ct` is valid and the working-tree copy carries container version 4,
# so reading the working tree would fail the case.
r="$(new_repo index)"
write_ct "$r/a/one.ct"
commit_all "$r"
write_ct "$r/a/staged.ct"
git -C "$r" add a/staged.ct
printf 'CTFS\001\004\000\000CTMD\007\000payload' >"$r/a/staged.ct"
write_ct "$r/a/untracked.ct"
check "--index counts the staged recordings" "$r" "executed=2 passed=2 failed=0 skipped=0" 0 "" --index

# No recording to verify still prints the counter, and fails.
r="$(new_repo empty)"
echo readme >"$r/README.md"
commit_all "$r"
check "no recording prints zero counts and fails" "$r" "executed=0 passed=0 failed=0 skipped=0" 1 \
  "FAIL: no committed recording to verify"

echo "TEST-COUNTS: executed=$cases passed=$((cases - case_failures)) failed=$case_failures skipped=0"
[ "$case_failures" -eq 0 ]
