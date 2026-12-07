#!/usr/bin/env bash
# Runs every tests/verify-*.sh, keeps going after a failure, and names each
# failing test at the end. CI calls this; it works the same on a workstation.
#
#   bash tests/run-all.sh                               # every test
#   bash tests/run-all.sh --exclude verify-foo.sh ...   # all but the named ones
#
# An excluded name that matches no test is an error, so a renamed or deleted
# test cannot leave a stale exclusion that silently skips its successor.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

usage() { echo "usage: $0 [--exclude verify-name.sh]..." >&2; exit 2; }

excluded=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --exclude) [ "$#" -ge 2 ] || usage; excluded+=("$2"); shift 2 ;;
    *) usage ;;
  esac
done

is_excluded() {
  local name="$1" skip
  for skip in ${excluded[@]+"${excluded[@]}"}; do
    [ "$skip" = "$name" ] && return 0
  done
  return 1
}

for skip in ${excluded[@]+"${excluded[@]}"}; do
  # A bare test name only: a path (../x, tests/verify-a.sh) could name a file outside the set.
  case "$skip" in
    */*|.*) echo "ERROR: --exclude $skip: give a bare verify-*.sh name, not a path" >&2; exit 2 ;;
    verify-*.sh) ;;
    *) echo "ERROR: --exclude $skip: only verify-*.sh names can be excluded" >&2; exit 2 ;;
  esac
  [ -f "$ROOT/tests/$skip" ] || { echo "ERROR: --exclude $skip matches no file in tests/" >&2; exit 2; }
done

in_actions() { [ "${GITHUB_ACTIONS:-}" = "true" ]; }

passed=0
failed=()
for test in "$ROOT"/tests/verify-*.sh; do
  name="$(basename "$test")"
  if is_excluded "$name"; then
    echo "SKIP $name (excluded by caller)"
    continue
  fi
  in_actions && echo "::group::$name"
  if bash "$test"; then
    status=0
  else
    status=$?
  fi
  in_actions && echo "::endgroup::"
  if [ "$status" -eq 0 ]; then
    echo "ok   $name"
    passed=$((passed + 1))
  else
    echo "FAIL $name (exit $status)"
    in_actions && echo "::error title=$name::tests/$name exited $status"
    failed+=("$name")
  fi
done

echo "passed: $passed, failed: ${#failed[@]}, excluded: ${#excluded[@]}"
if [ "${#failed[@]}" -gt 0 ]; then
  printf 'FAILED: %s\n' "${failed[@]}"
  exit 1
fi
