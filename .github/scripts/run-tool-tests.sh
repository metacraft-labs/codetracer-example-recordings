#!/usr/bin/env bash
# Build and run this repository's own test programs:
#
#   test_ct_credential_scan  .github/scripts/test_ct_credential_scan.nim,
#                            against <tools-dir>/ct-credential-scan
#   test_ct_member_names     .github/scripts/test_ct_member_names.nim,
#                            against <tools-dir>/ct-member-names
#   test_ct_leak_scan        .github/scripts/test_ct_leak_scan.nim, against
#                            ct-leak-scan, which this script builds first
#   test_meta_v6_to_v7       tools/meta-v6-to-v7/test_meta_v6_to_v7.nim
#
# Usage:
#   run-tool-tests.sh <tools-dir> [<codetracer-trace-format-nim> <nimcrypto>]
#
# <tools-dir> is where `build-verify-tools.sh` built ct-credential-scan and
# ct-member-names; ct-leak-scan and the test programs are built there too. The
# repositories default to the workspace siblings
# `../codetracer-trace-format-nim` and `../codetracer/libs/nimcrypto` (the copy
# tools/meta-v6-to-v7/README.md names); `provision-readers.sh` clones nimcrypto
# as `<parent-dir>/nimcrypto`, at the revision codetracer pins. Every program
# is compiled in codetracer-trace-format-nim's Nix dev shell (`nix develop`),
# as `build-verify-tools.sh` compiles the scanners; with `nix` absent, the
# current environment must supply `nim` and that repository's Nim
# dependencies. No program needs a recording host or special hardware: each
# writes the CTFS containers it checks with the real writer.
#
# Ends with one counter line, the form CI test audits read:
#
#   TEST-COUNTS: executed=N passed=N failed=N skipped=N
#
# Each case a program reports is one executed check: a line that starts,
# after at most two spaces, with `ok   ` or `PASS ` passed, and one that
# starts with `FAIL ` failed. The scanner output a program prints further
# indented under a failed case is not counted. A program that does not
# build, exits non-zero without reporting a failed case (a failed `doAssert`
# stops test_meta_v6_to_v7 at its block) or reports no case at all is one
# more failed check, and so is test_ct_leak_scan when ct-leak-scan does not
# build. Nothing is skipped. A wrong argument (a missing scanner, a directory
# that is not the repository named) is a usage error: exit 2 and no counter
# line. Exits 1 if any check failed. `test_run_tool_tests.sh` holds these
# rules.

set -uo pipefail

if [ "$#" -ne 1 ] && [ "$#" -ne 3 ]; then
  echo "usage: $0 <tools-dir> [<codetracer-trace-format-nim> <nimcrypto>]" >&2
  exit 2
fi
REPO="$(git rev-parse --show-toplevel)" || exit 2
abs_dir() { (cd "$1" 2>/dev/null && pwd); }
if ! OUT="$(abs_dir "$1")"; then
  echo "error: $1 is not a directory" >&2
  exit 2
fi
NIM_REPO_ARG="${2:-$REPO/../codetracer-trace-format-nim}"
NIMCRYPTO_ARG="${3:-$REPO/../codetracer/libs/nimcrypto}"
NIM_REPO="$(abs_dir "$NIM_REPO_ARG")"
NIMCRYPTO="$(abs_dir "$NIMCRYPTO_ARG")"
for tool in ct-credential-scan ct-member-names; do
  if [ ! -x "$OUT/$tool" ]; then
    echo "error: $OUT/$tool is not an executable; build it with build-verify-tools.sh" >&2
    exit 2
  fi
done
if [ -z "$NIM_REPO" ] || [ ! -d "$NIM_REPO/src/codetracer_ctfs" ]; then
  echo "error: $NIM_REPO_ARG is not a codetracer-trace-format-nim checkout" >&2
  exit 2
fi
if [ -z "$NIMCRYPTO" ] || [ ! -f "$NIMCRYPTO/nimcrypto/sha2.nim" ]; then
  echo "error: $NIMCRYPTO_ARG is not a nimcrypto checkout (no nimcrypto/sha2.nim)" >&2
  exit 2
fi
cd "$REPO" || exit 2

LOGS="$(mktemp -d)"
trap 'rm -rf "$LOGS"' EXIT

# in_nim_shell <command...>: run in codetracer-trace-format-nim's dev shell,
# or in the current environment when `nix` is absent.
in_nim_shell() {
  if command -v nix >/dev/null 2>&1 && [ -f "$NIM_REPO/flake.nix" ]; then
    (cd "$NIM_REPO" && nix develop --command "$@")
  else
    (cd "$NIM_REPO" && "$@")
  fi
}

# build <name> <nim options and source...>: compile <tools-dir>/<name>, the
# compiler's output kept in $LOGS/<name>.build. Each program gets its own
# nimcache in $LOGS: Nim's default one is keyed by the module name alone, so
# two runs on one host would build from each other's intermediate files.
build() {
  local name="$1"
  shift
  in_nim_shell nim c --hints:off --nimcache:"$LOGS/nimcache/$name" -o:"$OUT/$name" "$@" \
    >"$LOGS/$name.build" 2>&1
}

n_passed=0
n_failed=0

# build_failed <test> <what> <name>: count <test> failed because <what>, the
# program <name>, does not build, and print the compiler's last lines.
build_failed() {
  echo "FAIL $1: $2 does not build"
  tail -n 25 "$LOGS/$3.build" | sed 's/^/       /'
  n_failed=$((n_failed + 1))
}

# run_test <name> <program> [<args>...]: run a built test program, print its
# output, and count the cases it reports.
run_test() {
  local name="$1"
  shift
  local log="$LOGS/$name.out" rc passed failed extra=0 why
  echo "== $name"
  "$@" >"$log" 2>&1
  rc=$?
  cat "$log"
  passed="$(grep -cE '^ {0,2}(ok|PASS) ' "$log")"
  failed="$(grep -cE '^ {0,2}FAIL ' "$log")"
  if [ "$failed" -eq 0 ] && [ "$rc" -ne 0 ]; then
    extra=1
    why="; it exited $rc without reporting a failed case"
  elif [ "$passed" -eq 0 ] && [ "$failed" -eq 0 ]; then
    extra=1
    why="; it reported no case"
  else
    why=" (exit $rc)"
  fi
  n_passed=$((n_passed + passed))
  n_failed=$((n_failed + failed + extra))
  if [ $((failed + extra)) -eq 0 ]; then
    echo "OK   $name: $passed passed"
  else
    echo "FAIL $name: $passed passed, $failed failed$why"
  fi
}

# The scanners' self-tests, each against the scanner whose cases it plants.
if build test_ct_credential_scan -d:release -p:src "$REPO/.github/scripts/test_ct_credential_scan.nim"; then
  run_test test_ct_credential_scan "$OUT/test_ct_credential_scan" "$OUT/ct-credential-scan"
else
  build_failed test_ct_credential_scan test_ct_credential_scan test_ct_credential_scan
fi

if build test_ct_member_names -d:release -p:src "$REPO/.github/scripts/test_ct_member_names.nim"; then
  run_test test_ct_member_names "$OUT/test_ct_member_names" "$OUT/ct-member-names"
else
  build_failed test_ct_member_names test_ct_member_names test_ct_member_names
fi

if ! build ct-leak-scan -d:release -p:src "$REPO/.github/scripts/ct_leak_scan.nim"; then
  build_failed test_ct_leak_scan "the scanner it tests, ct-leak-scan," ct-leak-scan
elif build test_ct_leak_scan -d:release -p:src "$REPO/.github/scripts/test_ct_leak_scan.nim"; then
  run_test test_ct_leak_scan "$OUT/test_ct_leak_scan" "$OUT/ct-leak-scan"
else
  build_failed test_ct_leak_scan test_ct_leak_scan test_ct_leak_scan
fi

# The meta.dat v6 -> v7 converter's test, built as its README builds it, with
# nimcrypto for the sha256 of the committed fixtures it pins.
if build test_meta_v6_to_v7 --path:"$NIM_REPO/src" --path:"$NIMCRYPTO" \
  "$REPO/tools/meta-v6-to-v7/test_meta_v6_to_v7.nim"; then
  run_test test_meta_v6_to_v7 "$OUT/test_meta_v6_to_v7"
else
  build_failed test_meta_v6_to_v7 test_meta_v6_to_v7 test_meta_v6_to_v7
fi

rev() { git -C "$1" rev-parse --short HEAD 2>/dev/null || echo "not a git checkout"; }
echo "built against codetracer-trace-format-nim @ $(rev "$NIM_REPO") and nimcrypto @ $(rev "$NIMCRYPTO")"
echo "TEST-COUNTS: executed=$((n_passed + n_failed)) passed=$n_passed failed=$n_failed skipped=0"
[ "$n_failed" -eq 0 ]
