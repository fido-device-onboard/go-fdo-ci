#! /usr/bin/env bash

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)/../ci/test-onboarding.sh"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)/utils.sh"

# Allow running directly
[[ "${BASH_SOURCE[0]}" != "$0" ]] || {
  # Fail through the trap (artifacts + guest reset) also when the
  # start-of-scenario assert below fails, before run_test sets its
  # own trap.
  trap on_failure EXIT
  assert_clean_state
  run_test
  trap - EXIT
  cleanup
}
