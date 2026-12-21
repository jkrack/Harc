"""Check HarcMobile manifest structure and drift, without deciding disclosures."""
import json
from pathlib import Path
import plistlib
import re
import sys
from xml.parsers.expat import ExpatError


TYPE = "NSPrivacyCollectedDataType"
LINKED = TYPE + "Linked"
TRACKING = TYPE + "Tracking"
PURPOSES = TYPE + "Purposes"

# File identity checks and app-local preferences (Host cache and relay setting).
REQUIRED_APIS = [
    {"NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategoryFileTimestamp",
     "NSPrivacyAccessedAPITypeReasons": ["C617.1"]},
    {"NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategoryUserDefaults",
     "NSPrivacyAccessedAPITypeReasons": ["CA92.1"]},
]


class UniqueKeys(dict):
    """Do not let a second value silently replace a privacy declaration."""

    def __init__(self, pairs=()):
        super().__init__()
        for key, value in pairs:
            self[key] = value

    def __setitem__(self, key, value):
        if key in self:
            raise ValueError("duplicate privacy declaration key")
        super().__setitem__(key, value)


def validate_collection(entries):
    # Apple TN3184. Check raw identifier form, leaving category selection to review.
    if not isinstance(entries, list):
        raise ValueError("expected a collected-data array")
    seen = set()
    for entry in entries:
        if not isinstance(entry, dict) or set(entry) != {TYPE, LINKED, TRACKING, PURPOSES}:
            raise ValueError("expected exactly the four TN3184 keys per data type")
        name = entry[TYPE]
        if not isinstance(name, str) or not re.fullmatch(r"NSPrivacyCollectedDataType[A-Za-z0-9]+", name):
            raise ValueError("invalid collected-data type")
        if name in seen:
            raise ValueError("duplicate collected-data type")
        seen.add(name)
        # Python equality alone would accept integer 0/1 as booleans.
        if type(entry[LINKED]) is not bool or entry[TRACKING] is not False:
            raise ValueError("linked must be boolean and tracking must be false")
        purposes = entry[PURPOSES]
        if not isinstance(purposes, list) or not purposes or not all(
            isinstance(p, str) and re.fullmatch(r"NSPrivacyCollectedDataTypePurpose[A-Za-z0-9]+", p)
            for p in purposes
        ) or len(set(purposes)) != len(purposes):
            raise ValueError("expected distinct collected-data purpose identifiers")
    return entries


def read_manifest(path):
    manifest = plistlib.loads(path.read_bytes(), dict_type=UniqueKeys)
    if not isinstance(manifest, dict) or manifest.get("NSPrivacyTracking") is not False:
        raise ValueError("tracking must be boolean false")
    if manifest.get("NSPrivacyTrackingDomains", []) != []:
        raise ValueError("tracking domains must be absent or an empty array")
    if manifest.get("NSPrivacyAccessedAPITypes") != REQUIRED_APIS:
        raise ValueError("required-reason declarations differ from the expected categories and reasons")
    return validate_collection(manifest.get("NSPrivacyCollectedDataTypes"))


def validate(root, path):
    reference = root / "HarcMobileAppTests/ExpectedCollectedDataTypes.json"
    expected = validate_collection(json.loads(reference.read_text(), object_pairs_hook=UniqueKeys))
    actual = read_manifest(path)
    if actual != expected:
        raise ValueError("collected data differs from ExpectedCollectedDataTypes.json")
    source = root / "HarcMobileApp/PrivacyInfo.xcprivacy"
    if path != source and actual != read_manifest(source):
        raise ValueError("packaged collected data differs from source")


if __name__ == "__main__":
    try:
        validate(Path(sys.argv[1]), Path(sys.argv[2]))
    except (OSError, ExpatError, plistlib.InvalidFileException, json.JSONDecodeError):
        sys.exit("missing or unreadable manifest or collected-data reference")
    except ValueError as error:
        sys.exit(str(error))
