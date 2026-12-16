#!/bin/bash

set -euo pipefail

# Source the common CI test first (defines certs_dir via CI utils)
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)/test-onboarding.sh"

# Force all services to use HTTPS for this test.
manufacturer_protocol=https
manufacturer_url="${manufacturer_protocol}://${manufacturer_service}"
manufacturer_health_url="${manufacturer_url}/health"
rendezvous_protocol=https
rendezvous_url="${rendezvous_protocol}://${rendezvous_service}"
rendezvous_health_url="${rendezvous_url}/health"
owner_protocol=https
owner_url="${owner_protocol}://${owner_service}"
owner_health_url="${owner_url}/health"
owner_to0_insecure_tls="true"

# Rebuild rv_info with the updated rendezvous_protocol
rv_info="[{\"dns\": \"${rendezvous_dns}\", \"device_port\": \"${rendezvous_port}\", \"protocol\": \"${rendezvous_protocol}\", \"ip\": \"${rendezvous_ip}\", \"owner_port\": \"${rendezvous_port}\"}]"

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
