#!/bin/zsh
set -euo pipefail

source "$(dirname "$0")/build-concurrency.sh"
harc_configure_build_jobs

script_directory=${0:A:h}
repository_root=${script_directory:h}
minimum_free_kib=$((5 * 1024 * 1024))
mkdir -p "$repository_root/.build"
available_free_kib=$(df -Pk "$repository_root/.build/." | awk 'NR == 2 { print $4 }')
run_marker="/tmp/harc-run-pairing-lifecycle-e2e-$UID"

if [[ -z "$available_free_kib" || "$available_free_kib" -lt "$minimum_free_kib" ]]; then
    print -u2 "Pairing lifecycle E2E stopped: Harc requires at least 5 GiB free on the build volume."
    exit 1
fi

touch "$run_marker"
trap 'rm -f -- "$run_marker"' EXIT INT TERM
cd "$repository_root"
harc_swift test \
    --filter PairingLifecycleLoopbackIntegrationTests
