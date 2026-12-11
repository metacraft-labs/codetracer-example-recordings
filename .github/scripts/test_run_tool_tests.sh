#!/usr/bin/env bash
# Tests that CI runs this repository's test programs, and the counter line
# `run-tool-tests.sh` prints for the ones it runs.
#
# Usage:
#   test_run_tool_tests.sh
#
# This repository's rule for its tests:
#
#   - A test program is a tracked file whose name starts with `test`, `t_`,
#     `verify`, `check` or `e2e` (`test*`, `t_*`, `verify*`, `check*`,
#     `e2e*`: the names CI test audits treat as tests), anywhere but in the
#     recording trees (`mcr/`, `<language>/flow_test/`) and
#     `.github/workflows/`.
#   - Every test program is run by `verify-recordings.yml`, the one workflow
#     that runs without a person (pushes and pull requests to `dev` and
#     `stable`), or is listed, with the reason that workflow cannot run it,
#     in the "Manual-only tests" table of `.github/workflows/README.md`.
#   - What the workflow runs is read from the text: a program is run when its
#     path is on a line, not a comment, of a step's `run:` script, or of a
#     shell script under `.github/scripts/` that such a line names, followed
#     to any depth. This file is not followed: it names programs it does not
#     run.
#
# Three cases read the repository as committed: the workflow keeps those
# triggers and runs `run-tool-tests.sh` in a step; the step that verifies the
# recordings runs even when the tool tests fail, and a failure of either fails
# the job; every test program is run or listed as manual-only.
#
# The other cases run `run-tool-tests.sh` against stand-ins and compare its
# `TEST-COUNTS:` line and exit status with what each case expects. Mocks:
# `nim` is a stand-in that "builds" each program as a shell script printing
# the case lines the case's plan gives it, or fails to build it; the scanners
# and the two repositories are placeholders. This is justified because the
# unit under test is the script's tallying of what the programs report, not
# the programs: they need the codetracer-trace-format-nim toolchain, and the
# workflow builds and runs them for real in a later step. The all-pass case
# also checks that the script builds every `test_*.nim` the repository holds
# and runs each scanner's test against that scanner.
#
# Prints one line per case and a `TEST-COUNTS:` line for the cases, and exits
# non-zero if any case fails. A failing case prints the run's output with its
# counter line renamed, so a CI audit counts only this script's own line.

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)" || exit 2
SELF=".github/scripts/$(basename "$0")"
WORKFLOW="$REPO/.github/workflows/verify-recordings.yml"
README="$REPO/.github/workflows/README.md"
RECORDING_TREES='^(mcr/|(c|go|javascript|nim|python|ruby|rust)/flow_test/)'
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cases=0
case_failures=0
# report <name> <problem>: one case's verdict; an empty problem passes.
report() {
  cases=$((cases + 1))
  if [ -n "$2" ]; then
    echo "FAIL $1: $2"
    case_failures=$((case_failures + 1))
  else
    echo "OK   $1"
  fi
}

# run_lines <workflow>: the lines of its steps' `run:` scripts that are not
# comments, in the inline form (`run: <command>`) and the block form (`run: |`
# and the lines indented deeper than the key) alike.
run_lines() {
  awk '
    function indent(s) { match(s, /^ */); return RLENGTH }
    block {
      if ($0 ~ /^[[:space:]]*$/) next
      if (indent($0) > key) { print; next }
      block = 0
    }
    /^[[:space:]]*(- )?run:/ {
      key = indent($0)
      if ($0 ~ /^[[:space:]]*- /) key += 2
      value = $0
      sub(/^[[:space:]]*(- )?run:[[:space:]]*/, "", value)
      if (value ~ /^[|>][-+]?[[:space:]]*$/) block = 1
      else print value
    }' "$1" | grep -v '^[[:space:]]*#'
}

# reached_text: the workflow's `run:` lines, and the non-comment lines of each
# tracked shell script under .github/scripts/ that they name, followed until
# no new script is named.
reached_text() {
  local text new path seen=" "
  text="$(run_lines "$WORKFLOW")"
  while :; do
    new=""
    while IFS= read -r path; do
      case "$seen" in *" $path "*) continue ;; esac
      seen="$seen$path "
      case "$path" in *.sh) ;; *) continue ;; esac
      if [ "$path" = "$SELF" ] || [ ! -f "$REPO/$path" ]; then
        continue
      fi
      new="$new
$(grep -v '^[[:space:]]*#' "$REPO/$path")"
    done < <(printf '%s\n' "$text" | grep -oE '\.github/scripts/[A-Za-z0-9_.-]+' | sort -u)
    if [ -z "$new" ]; then
      break
    fi
    text="$text$new"
  done
  printf '%s\n' "$text"
}

# recordings_problem: why a failed tool-test step would stop the workflow's
# recordings check, or a failure of either would not fail the job; nothing if
# neither. Reads each step's `id:`, `if:`, `continue-on-error:` and `run:`
# keys, `run:` in the inline and the block form.
recordings_problem() {
  awk '
    function indent(s) { match(s, /^ */); return RLENGTH }
    function value(s) {
      sub(/^[[:space:]]*[A-Za-z-]+:[[:space:]]*/, "", s); sub(/[[:space:]]+$/, "", s); return s
    }
    in_steps && $0 !~ /^[[:space:]]*(#.*)?$/ && indent($0) <= steps { in_steps = 0; block = 0 }
    /^[[:space:]]*steps:[[:space:]]*$/ { in_steps = 1; steps = indent($0); item = -1; next }
    !in_steps { next }
    block {
      if ($0 ~ /^[[:space:]]*$/ || indent($0) > key) {
        if ($0 !~ /^[[:space:]]*#/) run[n] = run[n] " " $0
        next
      }
      block = 0
    }
    /^[[:space:]]*- / && (item < 0 || indent($0) == item) { item = indent($0); n++ }
    {
      line = $0
      if (indent(line) == item && substr(line, item + 1, 2) == "- ") {
        line = substr(line, 1, item) "  " substr(line, item + 3)
      }
      if (indent(line) != item + 2) next
      if (line ~ /^ *id:/) id[n] = value(line)
      else if (line ~ /^ *if:/) cond[n] = value(line)
      else if (line ~ /^ *continue-on-error:/) coe[n] = value(line)
      else if (line ~ /^ *run:/) {
        key = item + 2
        v = value(line)
        if (v ~ /^[|>][-+]?$/) block = 1
        else run[n] = run[n] " " v
      }
    }
    END {
      for (i = n; i >= 1; i--) {
        if (run[i] ~ /\.github\/scripts\/run-tool-tests\.sh/) tests = i
        if (run[i] ~ /\.github\/scripts\/verify-all-recordings\.sh/) recordings = i
      }
      if (!tests || !recordings) {
        print "no step runs run-tool-tests.sh, or none runs verify-all-recordings.sh"
      } else if (coe[tests] !~ /^(false)?$/ || coe[recordings] !~ /^(false)?$/) {
        print "a failure of the tool tests or of the recordings check does not fail the job (continue-on-error)"
      } else if (recordings > tests) {
        c = cond[recordings]
        if (c !~ /always\(\)|!cancelled\(\)/ || c ~ /success\(\)/ ||
          (id[tests] != "" && index(c, "steps." id[tests] "."))) {
          print "the recordings check is skipped when the tool tests fail: its if: is \"" c "\"," \
            " want always() or !cancelled(), without success() or the tool-test step"
        }
      }
    }' "$WORKFLOW"
}

# manual_only_reason <path>: the reason the "Manual-only tests" table of the
# workflows README gives for <path>, if it lists it.
manual_only_reason() {
  awk -F '|' -v want="\`$1\`" '
    /^#/ { section = ($0 ~ /^#+ Manual-only tests/); next }
    section && NF >= 4 {
      name = $2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", name)
      reason = $3; gsub(/^[[:space:]]+|[[:space:]]+$/, "", reason)
      if (name == want && reason != "") { print reason; exit }
    }' "$README"
}

# --- The workflow reaches every test program -------------------------------

problem=""
triggers="$(awk '/^on:/ { on = 1; next } /^[^[:space:]#]/ { on = 0 } on' "$WORKFLOW")"
if ! printf '%s\n' "$triggers" | grep -qE '^  push:' ||
  ! printf '%s\n' "$triggers" | grep -qE '^  pull_request:'; then
  problem="verify-recordings.yml no longer runs on pushes and pull requests"
elif ! run_lines "$WORKFLOW" | grep -qF '.github/scripts/run-tool-tests.sh'; then
  problem="no step of verify-recordings.yml runs .github/scripts/run-tool-tests.sh"
fi
report "verify-recordings runs on pushes and pull requests and runs run-tool-tests.sh" "$problem"

problem="$(recordings_problem)" || problem="cannot read the steps of verify-recordings.yml (awk exited $?)"
report "the recordings are verified when the tool tests fail, and either failure fails the job" "$problem"

reached="$(reached_text)"
unreached=""
while IFS= read -r path; do
  if printf '%s\n' "$reached" | grep -qF -- "$path" || [ -n "$(manual_only_reason "$path")" ]; then
    continue
  fi
  unreached="$unreached $path"
done < <(git -C "$REPO" ls-files | grep -vE "$RECORDING_TREES|^\.github/workflows/" |
  grep -E '(^|/)(test|t_|verify|check|e2e)[^/]*$')
report "every test program is run by verify-recordings or listed as manual-only with its reason" \
  "${unreached:+not run by a verify-recordings step, nor listed in the Manual-only tests table of .github/workflows/README.md:$unreached}"

# --- run-tool-tests.sh counts what the programs report ---------------------

BIN="$WORK/bin"
TF="$WORK/codetracer-trace-format-nim"
NC="$WORK/nimcrypto"
mkdir -p "$BIN" "$TF/src/codetracer_ctfs" "$NC/nimcrypto" "$WORK/no-scanners"
: >"$NC/nimcrypto/sha2.nim"

# The stand-in `nim c [options] -o:<out> <source>`: logs <source> to
# $PLAN/compiled and "builds" <out> as a copy of the plan file named after
# <source>'s module. A plan reading `nobuild` fails the build.
cat >"$BIN/nim" <<'EOF'
#!/usr/bin/env bash
out="" src=""
for a in "$@"; do
  case "$a" in
    -o:*) out="${a#-o:}" ;;
    -*) ;;
    *) src="$a" ;;
  esac
done
echo "$src" >>"$PLAN/compiled"
plan="$PLAN/$(basename "$src" .nim)"
if [ ! -f "$plan" ] || [ "$(head -n 1 "$plan")" = nobuild ]; then
  echo "$src(1, 1) Error: stand-in compile failure"
  exit 1
fi
cp "$plan" "$out" && chmod +x "$out"
EOF
chmod +x "$BIN/nim"

# set_plan <case-dir> <module> <shell commands | nobuild>: the stand-in program
# built from <module> logs its name and its first argument's to $PLAN/ran,
# then runs the commands; `nobuild` makes its build fail.
set_plan() {
  if [ "$3" = nobuild ]; then
    echo nobuild >"$1/plan/$2"
  else
    # shellcheck disable=SC2016 # expanded when the stand-in program runs
    printf '#!/usr/bin/env bash\necho "$(basename "$0") $(basename "${1:-}")" >>"$PLAN/ran"\n%s\n' "$3" >"$1/plan/$2"
  fi
}

# new_case: a fresh case directory, its tools/ holding the two scanners
# build-verify-tools.sh builds, and a plan in which every program builds and
# passes two cases. Prints its path.
new_case() {
  local dir
  dir="$(mktemp -d "$WORK/case.XXXXXX")"
  mkdir -p "$dir/tools" "$dir/plan"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$dir/tools/ct-credential-scan"
  cp "$dir/tools/ct-credential-scan" "$dir/tools/ct-member-names"
  chmod +x "$dir/tools/ct-credential-scan" "$dir/tools/ct-member-names"
  set_plan "$dir" ct_leak_scan 'exit 0'
  set_plan "$dir" test_ct_credential_scan "printf 'ok   clean\nok   env-auth-header\nall 2 cases passed\n'"
  set_plan "$dir" test_ct_member_names "printf '  ok   storable names pass\n  ok   a lossy key fails\nall checks passed\n'"
  set_plan "$dir" test_ct_leak_scan "printf 'ok   clean\nok   home-ascii\nall 2 cases passed\n'"
  set_plan "$dir" test_meta_v6_to_v7 "printf 'PASS a_v7_container_is_refused\nPASS the_committed_fixtures\n'"
  printf '%s\n' "$dir"
}

# check <name> <case-dir> <want-counts | none> <want-rc> <want-line> [<args>...]:
# run run-tool-tests.sh with <args> and the case's plan, and compare its
# counter line (the last line, or none), exit status and output with the
# case's. Sets OUT to the run's output.
OUT=""
check() {
  local name="$1" dir="$2" want_counts="$3" want_rc="$4" want_line="$5"
  shift 5
  local rc counts problem=""
  OUT="$(cd "$REPO" && PLAN="$dir/plan" PATH="$BIN:$PATH" bash .github/scripts/run-tool-tests.sh "$@" 2>&1)"
  rc=$?
  counts="$(printf '%s\n' "$OUT" | grep -c '^TEST-COUNTS: ')"
  if [ "$want_counts" = none ] && [ "$counts" -ne 0 ]; then
    problem="printed $counts TEST-COUNTS lines, want none"
  elif [ "$want_counts" != none ] && [ "$counts" -ne 1 ]; then
    problem="printed $counts TEST-COUNTS lines, want 1"
  elif [ "$want_counts" != none ] && [ "$(printf '%s\n' "$OUT" | tail -n 1)" != "TEST-COUNTS: $want_counts" ]; then
    problem="last line '$(printf '%s\n' "$OUT" | tail -n 1)', want 'TEST-COUNTS: $want_counts'"
  elif [ "$rc" -ne "$want_rc" ]; then
    problem="exit $rc, want $want_rc"
  elif [ -n "$want_line" ] && ! printf '%s\n' "$OUT" | grep -qF -- "$want_line"; then
    problem="no line containing '$want_line'"
  fi
  report "$name" "$problem"
  if [ -n "$problem" ]; then
    printf '%s\n' "$OUT" | sed -e 's/TEST-COUNTS:/inner counts:/' -e 's/^/       /'
  fi
}

# Every program builds and passes: each reported case is a passed check.
d="$(new_case)"
check "every program passes" "$d" "executed=8 passed=8 failed=0 skipped=0" 0 \
  "OK   test_meta_v6_to_v7: 2 passed" "$d/tools" "$TF" "$NC"
# ... and the script built every test program the repository holds, and the
# leak scanner, and ran each scanner's test against its scanner.
want="$( (
  git -C "$REPO" ls-files -- '*.nim' | grep -vE "$RECORDING_TREES" | grep -E '(^|/)test_[^/]*\.nim$'
  echo .github/scripts/ct_leak_scan.nim
) | sort)"
built="$(sed "s|^$REPO/||" "$d/plan/compiled" 2>/dev/null | sort)"
problem=""
if [ "$built" != "$want" ]; then
  problem="built: $(echo "$built" | tr '\n' ' ')want: $(echo "$want" | tr '\n' ' ')"
else
  for pair in "test_ct_credential_scan ct-credential-scan" "test_ct_member_names ct-member-names" \
    "test_ct_leak_scan ct-leak-scan"; do
    if ! grep -qxF "$pair" "$d/plan/ran"; then
      problem="${pair%% *} was not run against ${pair#* }"
    fi
  done
fi
report "every test program the repository holds is built and run against its scanner" "$problem"

# A failed case is counted failed. The scanner output a program indents under
# it is not counted.
d="$(new_case)"
set_plan "$d" test_ct_credential_scan \
  "printf 'ok   clean\nFAIL env-auth-header: exit 0 (want 1)\n      FAIL in the scanner output\n      ok   in the scanner output\n1 of 2 cases failed\n'; exit 1"
check "a failed case is counted failed" "$d" "executed=8 passed=7 failed=1 skipped=0" 1 \
  "FAIL test_ct_credential_scan: 1 passed, 1 failed (exit 1)" "$d/tools" "$TF" "$NC"

# A program that stops without reporting a failed case (a failed doAssert)
# adds one failed check to the cases it passed.
d="$(new_case)"
set_plan "$d" test_meta_v6_to_v7 \
  "printf 'PASS a_v7_container_is_refused\n'; echo 'Error: unhandled exception: [AssertionDefect]' >&2; exit 1"
check "a program that stops without a failed case adds a failed check" "$d" \
  "executed=8 passed=7 failed=1 skipped=0" 1 "FAIL test_meta_v6_to_v7: 1 passed, 0 failed; it exited 1 without reporting a failed case" "$d/tools" "$TF" "$NC"

# A program that reports no case is a failed check, though it exits 0.
d="$(new_case)"
set_plan "$d" test_ct_leak_scan 'exit 0'
check "a program that reports no case is a failed check" "$d" "executed=7 passed=6 failed=1 skipped=0" 1 \
  "FAIL test_ct_leak_scan: 0 passed, 0 failed; it reported no case" "$d/tools" "$TF" "$NC"

# A program that does not build is a failed check, and the others still run.
d="$(new_case)"
set_plan "$d" test_ct_member_names nobuild
check "a program that does not build is a failed check" "$d" "executed=7 passed=6 failed=1 skipped=0" 1 \
  "FAIL test_ct_member_names: test_ct_member_names does not build" "$d/tools" "$TF" "$NC"

# A scanner that does not build fails its test, once.
d="$(new_case)"
set_plan "$d" ct_leak_scan nobuild
check "a scanner that does not build fails its test" "$d" "executed=7 passed=6 failed=1 skipped=0" 1 \
  "FAIL test_ct_leak_scan: the scanner it tests, ct-leak-scan, does not build" "$d/tools" "$TF" "$NC"

# Usage errors print no counter line and exit 2.
d="$(new_case)"
check "no argument is a usage error" "$d" none 2 "usage:"
check "a tools directory without the scanners is a usage error" "$d" none 2 \
  "ct-credential-scan is not an executable" "$WORK/no-scanners" "$TF" "$NC"
check "a directory that is not nimcrypto is a usage error" "$d" none 2 \
  "is not a nimcrypto checkout" "$d/tools" "$TF" "$WORK/no-scanners"

echo "TEST-COUNTS: executed=$cases passed=$((cases - case_failures)) failed=$case_failures skipped=0"
[ "$case_failures" -eq 0 ]
