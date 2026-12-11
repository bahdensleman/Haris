#!/usr/bin/env bash
set -euo pipefail

stage="setup"
finish() {
  result=$?
  trap - EXIT
  if [ "$result" -eq 0 ]; then
    printf '\nCHECK PASSED\n'
  else
    printf '\nCHECK FAILED (stage: %s, exit: %s)\n' "$stage" "$result"
  fi
  exit "$result"
}
trap finish EXIT

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
stage="app build"
swift build
printf 'Build: PASSED\n'

stage="swift test (nine existing checks)"
swift test | awk '
  { print; fflush() }
  /^PASS[[:space:]]/ { passed++ }
  /^FAIL[[:space:]]/ { failed++ }
  END {
    total = passed + failed
    printf "Checks: %d passed, %d failed, %d of 9 reported\n", passed, failed, total
    if (total != 9 || failed != 0) exit 1
  }
'
