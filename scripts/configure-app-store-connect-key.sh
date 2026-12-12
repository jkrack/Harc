#!/usr/bin/env bash
set -euo pipefail

ISSUER_ID="$(osascript -e 'text returned of (display dialog "Enter the Issuer ID from App Store Connect:" default answer "" with title "Harc App Store API")')"
KEY_ID="$(osascript -e 'text returned of (display dialog "Enter the Key ID from App Store Connect:" default answer "" with title "Harc App Store API")')"
PRIVATE_KEY="$(osascript -e 'POSIX path of (choose file with prompt "Choose the downloaded App Store Connect .p8 key")')"

python3 scripts/configure-app-store-connect-key.py \
  --issuer-id "$ISSUER_ID" \
  --key-id "$KEY_ID" \
  --private-key "$PRIVATE_KEY"

./scripts/conductor-release.py app-store-api-check
