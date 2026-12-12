#!/usr/bin/env python3
"""Save Harc's App Store Connect API key in the login Keychain."""

from __future__ import annotations

import argparse
from pathlib import Path

from harc_app_store_connect import AppStoreConnectError, install_keychain_configuration


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--issuer-id", required=True)
    parser.add_argument("--key-id", required=True)
    parser.add_argument("--private-key", required=True, type=Path)
    arguments = parser.parse_args()
    try:
        config_path = install_keychain_configuration(
            issuer_id=arguments.issuer_id,
            key_id=arguments.key_id,
            private_key_path=arguments.private_key.expanduser(),
        )
    except AppStoreConnectError as error:
        parser.exit(1, f"error: {error}\n")
    print("App Store Connect API key saved in the login Keychain.")
    print(f"Non-secret IDs saved in {config_path}.")
    print("The selected .p8 source file was not deleted.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
