#!/usr/bin/env bash
set -u

# Validate repository-side inputs for a HarcMobile App Store candidate and,
# when supplied, the resulting Xcode archive or locally exported distribution
# app. Xcode may repackage and distribution-sign an archive during export or
# upload, so archive signing and distribution signing are deliberately checked
# as separate stages.
#
# Usage:
#   ./scripts/preflight-harcmobile-app-store.sh [--archive <path.xcarchive>] \
#     [--distribution-app <path/Harc.app>] [--screenshots-dir <path>] \
#     [--submission-metadata <path>] [--check-public-urls] [--report-only]
#
# This command intentionally does not claim external qualification. Physical
# device matrices, secondary-Mac evidence, relay staging/deployment evidence,
# and App Store Connect decisions remain in the evidence matrix.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ARCHIVE=""
DISTRIBUTION_APP=""
SCREENSHOTS_DIR=""
SUBMISSION_METADATA=""
CHECK_PUBLIC_URLS=0
REPORT_ONLY=0
FAILURES=0
EXPECTED_TEAM_ID="63TNU5M7P4"
EXPECTED_SOURCE_COMMIT="$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || true)"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --archive)
      if [[ $# -lt 2 ]]; then
        echo "error: --archive requires a path" >&2
        exit 64
      fi
      ARCHIVE="$2"
      shift 2
      ;;
    --distribution-app)
      if [[ $# -lt 2 ]]; then
        echo "error: --distribution-app requires a path" >&2
        exit 64
      fi
      DISTRIBUTION_APP="$2"
      shift 2
      ;;
    --screenshots-dir)
      if [[ $# -lt 2 ]]; then
        echo "error: --screenshots-dir requires a path" >&2
        exit 64
      fi
      SCREENSHOTS_DIR="$2"
      shift 2
      ;;
    --submission-metadata)
      if [[ -z "${2:-}" || "$2" == --* || -n "$SUBMISSION_METADATA" ]]; then
        echo "error: --submission-metadata requires a path" >&2
        exit 64
      fi
      SUBMISSION_METADATA="$2"
      shift 2
      ;;
    --check-public-urls)
      CHECK_PUBLIC_URLS=1
      shift
      ;;
    --report-only)
      REPORT_ONLY=1
      shift
      ;;
    *)
      echo "usage: $0 [--archive <path.xcarchive>] [--distribution-app <path/Harc.app>] [--screenshots-dir <path>] [--submission-metadata <path>] [--check-public-urls] [--report-only]" >&2
      exit 64
      ;;
  esac
done

pass() {
  echo "PASS  $1"
}

evidence() {
  echo "EVID  $1"
}

fail() {
  echo "OPEN  $1"
  FAILURES=$((FAILURES + 1))
}

require_equal() {
  local actual="$1"
  local expected="$2"
  local label="$3"
  if [[ "$actual" == "$expected" ]]; then
    pass "$label"
  else
    fail "$label (expected '$expected', found '$actual')"
  fi
}

# Keep source, archive, and exported-app declarations equally strict.
# CA92.1 covers the app-local Host presentation cache and relay preference.
# Apple reasons: https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitypereasons
require_mobile_privacy_manifest() {
  local manifest="$1"
  local label="$2"
  # Optional means absent, not a present value of the wrong plist type.
  local domains_type
  if domains_type="$(plutil -type NSPrivacyTrackingDomains "$manifest" 2>/dev/null)"; then
    require_equal "$domains_type" "array" "$label tracking domains must be an array"
  fi
  local index
  local category
  local reason
  require_equal \
    "$(plutil -extract NSPrivacyAccessedAPITypes raw -expect array -o - "$manifest" 2>/dev/null || true)" \
    "2" \
    "$label contains exactly two required-reason API declarations"
  for index in 0 1; do
    if [[ "$index" == "0" ]]; then
      category="NSPrivacyAccessedAPICategoryFileTimestamp"
      reason="C617.1"
    else
      category="NSPrivacyAccessedAPICategoryUserDefaults"
      reason="CA92.1"
    fi
    require_equal \
      "$(plutil -extract NSPrivacyAccessedAPITypes.$index.NSPrivacyAccessedAPIType raw -expect string -o - "$manifest" 2>/dev/null || true)" \
      "$category" \
      "$label category $index"
    require_equal \
      "$(plutil -extract NSPrivacyAccessedAPITypes.$index.NSPrivacyAccessedAPITypeReasons raw -expect array -o - "$manifest" 2>/dev/null || true)" \
      "1" \
      "$label category $index reason count"
    require_equal \
      "$(plutil -extract NSPrivacyAccessedAPITypes.$index.NSPrivacyAccessedAPITypeReasons.0 raw -expect string -o - "$manifest" 2>/dev/null || true)" \
      "$reason" \
      "$label category $index reason"
  done
}

require_nonempty() {
  local actual="$1"
  local label="$2"
  if [[ -n "$actual" ]]; then
    pass "$label"
  else
    fail "$label is missing"
  fi
}

require_contains() {
  local actual="$1"
  local expected="$2"
  local label="$3"
  if [[ "$actual" == *"$expected"* ]]; then
    pass "$label"
  else
    fail "$label (expected to contain '$expected', found '${actual:-missing}')"
  fi
}

codesign_entitlement() {
  local app="$1"
  local key="$2"
  local escaped_key="${key//./\\.}"
  codesign -d --entitlements :- "$app" 2>/dev/null \
    | plutil -extract "$escaped_key" raw -o - - 2>/dev/null \
    || true
}

profile_value() {
  local profile="$1"
  local key="$2"
  security cms -D -i "$profile" 2>/dev/null \
    | plutil -extract "$key" raw -o - - 2>/dev/null \
    || true
}

require_future_profile_date() {
  local actual="$1"
  local label="$2"
  local expiration_epoch
  local now_epoch
  # The profile timestamp is UTC; a literal Z in the format does not set BSD date's zone.
  expiration_epoch="$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$actual" '+%s' 2>/dev/null || true)"
  now_epoch="$(date -u '+%s')"
  if [[ -n "$expiration_epoch" && "$expiration_epoch" -gt "$now_epoch" ]]; then
    pass "$label ($actual)"
  else
    fail "$label must be a future UTC date (found '${actual:-missing}')"
  fi
}

PUBLIC_SUPPORT_URL="https://github.com/jkrack/Harc/blob/main/docs/support/harcmobile-support.md"
PUBLIC_PRIVACY_URL="https://github.com/jkrack/Harc/blob/main/docs/privacy/harc-mobile-privacy-policy.md"

# A value ends at the next known metadata field or Markdown heading.
# Bullets and emphasis are body text and must remain in the length checks.
metadata_block() {
  local marker="$1"
  awk -v marker="$marker" '
    { line = $0; sub(/[[:space:]]+$/, "", line) }
    line == marker { found = 1; next }
    found && (line ~ /^\*\*(Name|Subtitle|Promotional text|Description|Keywords|Review notes)\*\*$/ ||
              line == "**What\047s New (future updates; not entered for the first version)**" ||
              line ~ /^ ? ? ?##?#?#?#?#?[ \t]/) { exit }
    found { print }
  ' "$METADATA"
}

metadata_single_line() {
  metadata_block "$1" | awk 'NF { print; exit }'
}

validate_metadata_sections() {
  /usr/bin/python3 - "$METADATA" <<'PY_METADATA'
import re
import sys
from pathlib import Path

required = {"Name", "Description", "Keywords", "Review notes"}
optional = {"Subtitle", "Promotional text"}
fields = required | optional
single_line = {"Name", "Subtitle", "Keywords"}
sections = {field: [] for field in fields}
errors = []
active = None
for line in Path(sys.argv[1]).read_text().splitlines():
    stripped = line.strip()
    # Recognize misspelled Markdown delimiters as boundaries too, so their
    # text cannot silently become the previous field's value.
    label = stripped.rstrip(":").strip("*# \t")
    if label in fields:
        active = None
        if line.rstrip() != "**" + label + "**":
            errors.append(f"malformed metadata section: {label}")
        else:
            sections[label].append([])
            active = sections[label][-1]
    elif (stripped == "**What's New (future updates; not entered for the first version)**"
          or re.match(r"^ {0,3}#{1,6}[ \t]", line)):
        active = None
    elif active is not None:
        active.append(line)

for field in sorted(fields):
    values = sections[field]
    if len(values) > 1:
        errors.append(f"duplicate metadata section: {field}")
    if field in required and not values:
        errors.append(f"missing metadata section: {field}")
    for value in values:
        nonblank = [line for line in value if line.strip()]
        if field in required and not nonblank:
            errors.append(f"blank metadata section: {field}")
        if field in single_line and len(nonblank) > 1:
            errors.append(f"metadata section must be a single line: {field}")
for error in errors:
    print(error)
sys.exit(bool(errors))
PY_METADATA
}

character_count() {
  LC_ALL=en_US.UTF-8 wc -m | tr -d ' '
}

echo "==> HarcMobile repository preflight"

MOBILE_IDENTITY="$(/usr/bin/python3 -B "$REPO_ROOT/scripts/harc_release_identity.py" ios "$REPO_ROOT")"
read -r EXPECTED_VERSION EXPECTED_BUILD <<< "$MOBILE_IDENTITY"
require_nonempty "$EXPECTED_VERSION" "source marketing version"
require_nonempty "$EXPECTED_BUILD" "source project build number"
if /usr/bin/python3 -B "$REPO_ROOT/scripts/harc_release_identity.py" ios "$REPO_ROOT" --check-targets >/dev/null; then
  pass "Mac and mobile targets use their respective version settings"
else
  fail "invalid platform version bindings"
fi
if [[ "$EXPECTED_SOURCE_COMMIT" =~ ^[0-9a-f]{40}$ ]]; then
  pass "source commit is a full Git object ID"
else
  fail "source commit must be a full 40-character Git object ID"
fi
if [[ -n "$ARCHIVE" || -n "$DISTRIBUTION_APP" ]]; then
  ARTIFACT_SOURCE_STATUS="$(git -C "$REPO_ROOT" status --porcelain=v1 --untracked-files=all)"
  NON_RESOLVED_STATUS="$(grep -Ev '^ M Package\.resolved$' <<<"$ARTIFACT_SOURCE_STATUS" || true)"
  PACKAGE_STATUS="$(grep -E 'Package\.resolved$' <<<"$ARTIFACT_SOURCE_STATUS" || true)"
  PACKAGE_CHURN_VALID=1
  if [[ -n "$PACKAGE_STATUS" ]]; then
    if [[ "$PACKAGE_STATUS" != " M Package.resolved" ]] || ! \
      /usr/bin/python3 "$REPO_ROOT/scripts/validate-xcode-package-resolution.py" \
        <(git -C "$REPO_ROOT" show HEAD:Package.resolved) \
        "$REPO_ROOT/Package.resolved" "$REPO_ROOT/project.yml"; then
      PACKAGE_CHURN_VALID=0
    fi
  fi
  if [[ -z "$NON_RESOLVED_STATUS" && "$PACKAGE_CHURN_VALID" -eq 1 ]]; then
    pass "artifact checkout is clean except optional verified Xcode Package.resolved Sparkle churn"
  else
    fail "artifact checkout contains source changes beyond optional verified Xcode Package.resolved Sparkle churn"
  fi
fi

READINESS_EVIDENCE="$REPO_ROOT/docs/evidence/harcmobile-current-candidate-readiness.md"
EXPECTED_CANDIDATE_LINE="**Candidate configuration:** HarcMobile $EXPECTED_VERSION ($EXPECTED_BUILD), iOS 26+, iPhone only"
ACTUAL_CANDIDATE_LINE="$(grep -E '^\*\*Candidate configuration:\*\*' "$READINESS_EVIDENCE" 2>/dev/null || true)"
if [[ -f "$READINESS_EVIDENCE" && "$ACTUAL_CANDIDATE_LINE" == "$EXPECTED_CANDIDATE_LINE" ]]; then
  pass "current candidate record matches source version/build (identification only)"
else
  fail "current candidate record must match HarcMobile $EXPECTED_VERSION ($EXPECTED_BUILD)"
fi

AVAILABLE_GIB="$(df -Pk "$REPO_ROOT" | awk 'NR == 2 { print int($4 / 1024 / 1024) }')"
if [[ "$AVAILABLE_GIB" -ge 5 ]]; then
  pass "free disk is ${AVAILABLE_GIB} GiB (5 GiB operational floor)"
else
  fail "free disk is ${AVAILABLE_GIB} GiB (stop below the 5 GiB operational floor)"
fi

for PLIST in \
  "$REPO_ROOT/HarcMobileWidgets/Info.plist" \
  "$REPO_ROOT/HarcMobileSpikes/Info.plist" \
  "$REPO_ROOT/HarcMobileApp/Info.plist" \
  "$REPO_ROOT/HarcMobileApp/PrivacyInfo.xcprivacy" \
  "$REPO_ROOT/HarcMobileApp/HarcMobile.entitlements"; do
  if plutil -lint "$PLIST" >/dev/null; then
    pass "$(basename "$PLIST") is structurally valid"
  else
    fail "$(basename "$PLIST") is not structurally valid"
  fi
done

for PRODUCT in HarcMobileApp HarcMobileWidgets HarcMobileSpikes; do
  SOURCE_PLIST="$REPO_ROOT/$PRODUCT/Info.plist"
  for PAIR in 'CFBundleShortVersionString=$(MARKETING_VERSION)' 'CFBundleVersion=$(CURRENT_PROJECT_VERSION)' 'HarcBuildSHA=$(HARC_BUILD_SHA)'; do
    require_equal "$(plutil -extract "${PAIR%%=*}" raw -o - "$SOURCE_PLIST" 2>/dev/null || true)" \
      "${PAIR#*=}" "$PRODUCT ${PAIR%%=*} build setting"
  done
done

require_widget_identity() {
  local info="$1/PlugIns/HarcMobileWidgets.appex/Info.plist"
  if [[ ! -f "$info" ]]; then
    fail "embedded HarcMobileWidgets Info.plist is missing"
    return
  fi
  require_equal "$(plutil -extract CFBundleIdentifier raw -o - "$info")" \
    "com.harc.HarcMobile.RecordingActivity" "embedded widget bundle identifier"
  require_equal "$(plutil -extract CFBundleShortVersionString raw -o - "$info")" \
    "$EXPECTED_VERSION" "embedded widget marketing version"
  require_equal "$(plutil -extract CFBundleVersion raw -o - "$info")" \
    "$EXPECTED_BUILD" "embedded widget build number"
  require_equal "$(plutil -extract HarcBuildSHA raw -o - "$info")" \
    "$EXPECTED_SOURCE_COMMIT" "embedded widget source commit"
}

require_equal \
  "$(plutil -extract HarcPrivacyPolicyURL raw -o - "$REPO_ROOT/HarcMobileApp/Info.plist" 2>/dev/null || true)" \
  "$PUBLIC_PRIVACY_URL" \
  "packaged privacy-policy URL"
require_equal \
  "$(plutil -extract HarcRemoteRelayOrigin raw -o - "$REPO_ROOT/HarcMobileApp/Info.plist" 2>/dev/null || true)" \
  "https://relay.adaptcontext.com" \
  "packaged relay origin"
require_equal \
  "$(plutil -extract ITSAppUsesNonExemptEncryption raw -o - "$REPO_ROOT/HarcMobileApp/Info.plist" 2>/dev/null || true)" \
  "false" \
  "non-exempt encryption declaration"
require_equal \
  "$(plutil -extract UIBackgroundModes json -o - "$REPO_ROOT/HarcMobileApp/Info.plist" 2>/dev/null || true)" \
  '["audio"]' \
  "background mode is explicit user-started audio only"
require_equal \
  "$(plutil -extract NSBonjourServices json -o - "$REPO_ROOT/HarcMobileApp/Info.plist" 2>/dev/null || true)" \
  '["_harc._tcp"]' \
  "Bonjour service allowlist"
require_equal \
  "$(plutil -extract UISupportedInterfaceOrientations json -o - "$REPO_ROOT/HarcMobileApp/Info.plist" 2>/dev/null || true)" \
  '["UIInterfaceOrientationPortrait"]' \
  "iPhone orientation declaration"
require_equal \
  "$(plutil -extract UIRequiresFullScreen raw -o - "$REPO_ROOT/HarcMobileApp/Info.plist" 2>/dev/null || true)" \
  "true" \
  "full-screen iPhone declaration"
for USAGE_KEY in NSMicrophoneUsageDescription NSCameraUsageDescription NSLocalNetworkUsageDescription; do
  require_nonempty \
    "$(plutil -extract "$USAGE_KEY" raw -o - "$REPO_ROOT/HarcMobileApp/Info.plist" 2>/dev/null || true)" \
    "$USAGE_KEY"
done
require_equal \
  "$(plutil -extract NSPrivacyTracking raw -expect bool -o - "$REPO_ROOT/HarcMobileApp/PrivacyInfo.xcprivacy" 2>/dev/null || true)" \
  "false" \
  "privacy manifest tracking declaration"
require_equal \
  "$(plutil -extract NSPrivacyCollectedDataTypes raw -expect array -o - "$REPO_ROOT/HarcMobileApp/PrivacyInfo.xcprivacy" 2>/dev/null || true)" \
  "0" \
  "privacy manifest collected-data list is empty"
SOURCE_TRACKING_DOMAIN_COUNT="$(plutil -extract NSPrivacyTrackingDomains raw -o - "$REPO_ROOT/HarcMobileApp/PrivacyInfo.xcprivacy" 2>/dev/null || true)"
if [[ -z "$SOURCE_TRACKING_DOMAIN_COUNT" || "$SOURCE_TRACKING_DOMAIN_COUNT" == "0" ]]; then
  pass "privacy manifest tracking-domain list is absent or empty"
else
  fail "privacy manifest tracking-domain list must be absent or empty"
fi
require_mobile_privacy_manifest \
  "$REPO_ROOT/HarcMobileApp/PrivacyInfo.xcprivacy" \
  "privacy manifest"
require_equal \
  "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.default-data-protection' "$REPO_ROOT/HarcMobileApp/HarcMobile.entitlements" 2>/dev/null || true)" \
  "NSFileProtectionComplete" \
  "complete Data Protection entitlement"

# Inspect only the app target, independent of sibling target names/order.
# Extensions legitimately skip installation and cannot supply app requirements.
MOBILE_TARGET="$(awk '
  /^  HarcMobile:$/ { found = 1; print; next }
  found && (/^[^[:space:]#]/ || /^  [^[:space:]#]/) { exit }
  found { print }
' "$REPO_ROOT/project.yml")"
if [[ "$MOBILE_TARGET" == *'deploymentTarget: "26.0"'* ]] && \
  [[ "$MOBILE_TARGET" == *'PRODUCT_BUNDLE_IDENTIFIER: com.harc.HarcMobile'* ]] && \
  [[ "$MOBILE_TARGET" == *'TARGETED_DEVICE_FAMILY: 1'* ]] && \
  [[ "$MOBILE_TARGET" == *'SUPPORTS_MACCATALYST: NO'* ]] && \
  [[ "$MOBILE_TARGET" == *'SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD: NO'* ]] && \
  [[ "$MOBILE_TARGET" == *'HarcBuildSHA: "$(HARC_BUILD_SHA)"'* ]] && \
  [[ "$MOBILE_TARGET" == *'HARC_BUILD_SHA: unrecorded'* ]] && \
  [[ "$MOBILE_TARGET" != *'SKIP_INSTALL: YES'* ]]; then
  pass "iOS 26, iPhone-only, installable, source-identified Release settings"
else
  fail "expected iOS 26, iPhone-only, installable, source-identified settings are incomplete in project.yml"
fi

ICON_SET="$REPO_ROOT/HarcMobileApp/Assets.xcassets/AppIcon.appiconset"
ICON_CONTENTS="$ICON_SET/Contents.json"
if [[ ! -f "$ICON_CONTENTS" ]]; then
  fail "final AppIcon asset is missing at HarcMobileApp/Assets.xcassets/AppIcon.appiconset"
else
  ICON_FILE="$(/usr/bin/python3 -c '
import json, pathlib, sys
contents = pathlib.Path(sys.argv[1])
data = json.loads(contents.read_text())
for image in data.get("images", []):
    if image.get("size") == "1024x1024" and image.get("filename"):
        print(image["filename"])
        break
' "$ICON_CONTENTS")"
  if [[ -z "$ICON_FILE" || ! -f "$ICON_SET/$ICON_FILE" ]]; then
    fail "AppIcon does not contain a referenced 1024x1024 source image"
  else
    ICON_WIDTH="$(sips -g pixelWidth "$ICON_SET/$ICON_FILE" 2>/dev/null | awk '/pixelWidth/ { print $2 }')"
    ICON_HEIGHT="$(sips -g pixelHeight "$ICON_SET/$ICON_FILE" 2>/dev/null | awk '/pixelHeight/ { print $2 }')"
    ICON_ALPHA="$(sips -g hasAlpha "$ICON_SET/$ICON_FILE" 2>/dev/null | awk '/hasAlpha/ { print $2 }')"
    if [[ "$ICON_WIDTH" == "1024" && "$ICON_HEIGHT" == "1024" ]]; then
      pass "AppIcon source is 1024x1024"
    else
      fail "AppIcon source must be 1024x1024 (found ${ICON_WIDTH:-unknown}x${ICON_HEIGHT:-unknown})"
    fi
    if [[ "$ICON_ALPHA" == "no" ]]; then
      pass "AppIcon source has no alpha channel"
    else
      fail "AppIcon source must not contain an alpha channel (found ${ICON_ALPHA:-unknown})"
    fi
  fi
fi

REFERENCE="$REPO_ROOT/docs/app-store/harcmobile-metadata.md"
check_metadata() {
  local METADATA="$1"
  if [[ ! -f "$METADATA" ]]; then
    fail "App Store metadata deck is missing"
    return
  fi
  if SECTION_ERRORS="$(validate_metadata_sections)"; then
    pass "metadata section structure and required values"
  else
    fail "metadata section structure: $SECTION_ERRORS"
  fi
  NAME="$(metadata_single_line '**Name**')"
  SUBTITLE="$(metadata_single_line '**Subtitle**')"
  PROMOTIONAL_TEXT="$(metadata_block '**Promotional text**' | awk 'NF { if (text) text = text " "; text = text $0 } END { print text }')"
  DESCRIPTION="$(metadata_block '**Description**')"
  KEYWORDS="$(metadata_single_line '**Keywords**')"
  REVIEW_NOTES="$(metadata_block '**Review notes**')"

  if [[ "$2" == submission ]]; then
    EXPECTED_COPY="$(sed -n 's/^Approved copy SHA-256: `\([a-f0-9]\{64\}\)`$/\1/p' "$REFERENCE")"
    ACTUAL_COPY="$(
      printf '%s\0' "$NAME" "$SUBTITLE" "$PROMOTIONAL_TEXT" "$DESCRIPTION" "$KEYWORDS" "$REVIEW_NOTES" |
        shasum -a 256 | awk '{print $1}'
    )"
    if [[ "$EXPECTED_COPY" =~ ^[a-f0-9]{64}$ && "$ACTUAL_COPY" == "$EXPECTED_COPY" ]]; then
      pass "submission metadata matches approved copy"
    else
      fail "submission metadata differs from approved copy"
    fi
  fi
  NAME_COUNT="$(printf '%s' "$NAME" | character_count)"
  SUBTITLE_COUNT="$(printf '%s' "$SUBTITLE" | character_count)"
  PROMOTIONAL_COUNT="$(printf '%s' "$PROMOTIONAL_TEXT" | character_count)"
  DESCRIPTION_COUNT="$(printf '%s' "$DESCRIPTION" | character_count)"
  KEYWORD_BYTES="$(printf '%s' "$KEYWORDS" | wc -c | tr -d ' ')"
  REVIEW_NOTES_BYTES="$(printf '%s' "$REVIEW_NOTES" | wc -c | tr -d ' ')"

  if [[ "$NAME_COUNT" -le 30 && "$SUBTITLE_COUNT" -le 30 && \
        "$PROMOTIONAL_COUNT" -le 170 && "$DESCRIPTION_COUNT" -le 4000 && \
        "$KEYWORD_BYTES" -le 100 ]]; then
    pass "metadata limits (name $NAME_COUNT/30, subtitle $SUBTITLE_COUNT/30, promotional $PROMOTIONAL_COUNT/170, description $DESCRIPTION_COUNT/4000, keywords $KEYWORD_BYTES/100 bytes)"
  else
    fail "metadata exceeds a product-page limit (name $NAME_COUNT/30, subtitle $SUBTITLE_COUNT/30, promotional $PROMOTIONAL_COUNT/170, description $DESCRIPTION_COUNT/4000, keywords $KEYWORD_BYTES/100 bytes)"
  fi
  if [[ "$REVIEW_NOTES_BYTES" -le 4000 && "$REVIEW_NOTES_BYTES" -gt 0 ]]; then
    pass "App Review notes limit ($REVIEW_NOTES_BYTES/4000 bytes)"
  else
    fail "App Review notes must contain 1-4000 bytes (found $REVIEW_NOTES_BYTES)"
  fi

  SUPPORT_LINE="$(awk '/^- Support URL:/ { sub(/[[:space:]]+$/, ""); print }' "$METADATA")"
  SUPPORT_PAGE="$REPO_ROOT/docs/support/harcmobile-support.md"
  if [[ "$SUPPORT_LINE" == "- Support URL: <$PUBLIC_SUPPORT_URL>" && -f "$SUPPORT_PAGE" ]]; then
    pass "stable public support-page URL is recorded"
  else
    fail "expected one Support URL matching the public support page"
  fi
  PRIVACY_LINE="$(awk '/^- Privacy Policy URL:/ { sub(/[[:space:]]+$/, ""); print }' "$METADATA")"
  if [[ "$PRIVACY_LINE" == "- Privacy Policy URL: <$PUBLIC_PRIVACY_URL>" ]]; then
    pass "metadata privacy-policy URL matches the required app URL"
  else
    fail "expected one Privacy Policy URL matching the required app URL"
  fi
  SUPPORT_EMAIL='support@cloudarchitech.com'
  if [[ -f "$SUPPORT_PAGE" ]] && \
    grep -Fq "Email [$SUPPORT_EMAIL](mailto:$SUPPORT_EMAIL)." "$SUPPORT_PAGE" && \
    ! grep -Fq 'ACCOUNT_HOLDER_MONITORED_SUPPORT_EMAIL' "$SUPPORT_PAGE"; then
    pass "support page contains matching monitored email and mailto contact information"
  else
    fail "support page must contain the approved monitored email and matching mailto target"
  fi
}

check_metadata "$REFERENCE" reference
if [[ -n "$SUBMISSION_METADATA" ]]; then
  check_metadata "$SUBMISSION_METADATA" submission
else
  evidence "Public reference only. Check private copy separately with --submission-metadata."
fi

if [[ -n "$SCREENSHOTS_DIR" ]]; then
  echo ""
  echo "==> App Store screenshot preflight"
  if [[ ! -d "$SCREENSHOTS_DIR" ]]; then
    fail "screenshot directory does not exist: $SCREENSHOTS_DIR"
  else
    SCREENSHOT_NAMES=(
      "01-record"
      "02-recording"
      "03-review-sample"
      "04-library"
      "05-privacy-host"
    )
    for SCREENSHOT_NAME in "${SCREENSHOT_NAMES[@]}"; do
      SCREENSHOT="$SCREENSHOTS_DIR/harcmobile-${EXPECTED_VERSION}-${EXPECTED_BUILD}-${SCREENSHOT_NAME}-1290x2796.png"
      if [[ ! -f "$SCREENSHOT" ]]; then
        fail "required screenshot is missing: $(basename "$SCREENSHOT")"
        continue
      fi
      SCREENSHOT_WIDTH="$(sips -g pixelWidth "$SCREENSHOT" 2>/dev/null | awk '/pixelWidth/ { print $2 }')"
      SCREENSHOT_HEIGHT="$(sips -g pixelHeight "$SCREENSHOT" 2>/dev/null | awk '/pixelHeight/ { print $2 }')"
      SCREENSHOT_ALPHA="$(sips -g hasAlpha "$SCREENSHOT" 2>/dev/null | awk '/hasAlpha/ { print $2 }')"
      if [[ "$SCREENSHOT_WIDTH" == "1290" && "$SCREENSHOT_HEIGHT" == "2796" ]]; then
        pass "$(basename "$SCREENSHOT") is 1290x2796"
      else
        fail "$(basename "$SCREENSHOT") must be 1290x2796 (found ${SCREENSHOT_WIDTH:-unknown}x${SCREENSHOT_HEIGHT:-unknown})"
      fi
      if [[ "$SCREENSHOT_ALPHA" == "no" ]]; then
        pass "$(basename "$SCREENSHOT") has no alpha channel"
      else
        fail "$(basename "$SCREENSHOT") must not contain an alpha channel (found ${SCREENSHOT_ALPHA:-unknown})"
      fi
      evidence "$(basename "$SCREENSHOT") SHA-256: $(shasum -a 256 "$SCREENSHOT" | awk '{ print $1 }')"
    done
  fi
fi

if [[ "$CHECK_PUBLIC_URLS" -eq 1 ]]; then
  echo ""
  echo "==> Public App Store URL preflight"
  PUBLIC_SUPPORT_RAW_URL="https://raw.githubusercontent.com/jkrack/Harc/main/docs/support/harcmobile-support.md"
  for URL_LABEL in privacy-policy support; do
    if [[ "$URL_LABEL" == "privacy-policy" ]]; then
      PUBLIC_URL="$PUBLIC_PRIVACY_URL"
    else
      PUBLIC_URL="$PUBLIC_SUPPORT_URL"
    fi
    PUBLIC_STATUS="$(curl -L -sS -o /dev/null -w '%{http_code}' "$PUBLIC_URL" 2>/dev/null || true)"
    if [[ "$PUBLIC_STATUS" == "200" ]]; then
      pass "public $URL_LABEL URL resolves with HTTP 200"
    else
      fail "public $URL_LABEL URL must resolve with HTTP 200 (found ${PUBLIC_STATUS:-unreachable})"
    fi
  done
  PUBLIC_SUPPORT_BODY="$(curl -L -sS "$PUBLIC_SUPPORT_RAW_URL" 2>/dev/null || true)"
  if grep -Fq "Email [$SUPPORT_EMAIL](mailto:$SUPPORT_EMAIL)." <<<"$PUBLIC_SUPPORT_BODY"; then
    pass "published support page contains the approved monitored email and matching mailto target"
  else
    fail "published support page must contain the approved monitored email and matching mailto target"
  fi
fi

if [[ -n "$ARCHIVE" ]]; then
  echo ""
  echo "==> Xcode archive preflight"
  if [[ ! -d "$ARCHIVE" ]]; then
    fail "archive does not exist: $ARCHIVE"
  else
    ARCHIVE_INFO="$ARCHIVE/Info.plist"
    APP="$ARCHIVE/Products/Applications/Harc.app"
    APP_INFO="$APP/Info.plist"
    if [[ ! -f "$ARCHIVE_INFO" ]]; then
      fail "archive metadata Info.plist is missing"
    else
      require_equal \
        "$(plutil -extract ApplicationProperties.ApplicationPath raw -o - "$ARCHIVE_INFO" 2>/dev/null || true)" \
        "Applications/Harc.app" \
        "archive application path"
      require_equal \
        "$(plutil -extract ApplicationProperties.CFBundleIdentifier raw -o - "$ARCHIVE_INFO" 2>/dev/null || true)" \
        "com.harc.HarcMobile" \
        "archive metadata bundle identifier"
      require_equal \
        "$(plutil -extract ApplicationProperties.CFBundleShortVersionString raw -o - "$ARCHIVE_INFO" 2>/dev/null || true)" \
        "$EXPECTED_VERSION" "archive metadata marketing version"
      require_equal \
        "$(plutil -extract ApplicationProperties.CFBundleVersion raw -o - "$ARCHIVE_INFO" 2>/dev/null || true)" \
        "$EXPECTED_BUILD" "archive metadata build number"
      require_equal \
        "$(plutil -extract ApplicationProperties.Architectures json -o - "$ARCHIVE_INFO" 2>/dev/null || true)" \
        '["arm64"]' \
        "archive metadata architecture"
      require_nonempty \
        "$(plutil -extract ApplicationProperties.SigningIdentity raw -o - "$ARCHIVE_INFO" 2>/dev/null || true)" \
        "archive signing identity"
      require_equal \
        "$(plutil -extract ApplicationProperties.Team raw -o - "$ARCHIVE_INFO" 2>/dev/null || true)" \
        "$EXPECTED_TEAM_ID" \
        "archive signing team"
    fi
    if [[ ! -f "$APP_INFO" ]]; then
      fail "archive does not contain Products/Applications/Harc.app"
    else
      require_equal \
        "$(plutil -extract CFBundleIdentifier raw -o - "$APP_INFO" 2>/dev/null || true)" \
        "com.harc.HarcMobile" \
        "archived bundle identifier"
      require_equal \
        "$(plutil -extract MinimumOSVersion raw -o - "$APP_INFO" 2>/dev/null || true)" \
        "26.0" \
        "archived minimum iOS version"
      require_equal \
        "$(plutil -extract CFBundleShortVersionString raw -o - "$APP_INFO" 2>/dev/null || true)" \
        "$EXPECTED_VERSION" \
        "archived marketing version"
      require_equal \
        "$(plutil -extract CFBundleVersion raw -o - "$APP_INFO" 2>/dev/null || true)" \
        "$EXPECTED_BUILD" \
        "archived build number"
      require_equal \
        "$(plutil -extract HarcBuildSHA raw -o - "$APP_INFO" 2>/dev/null || true)" \
        "$EXPECTED_SOURCE_COMMIT" \
        "archived source commit"
      require_widget_identity "$APP"
      evidence "expected source commit: $EXPECTED_SOURCE_COMMIT"
      require_equal \
        "$(plutil -extract CFBundleSupportedPlatforms json -o - "$APP_INFO" 2>/dev/null || true)" \
        '["iPhoneOS"]' \
        "archived platform is iPhoneOS only"
      require_equal \
        "$(plutil -extract UIDeviceFamily json -o - "$APP_INFO" 2>/dev/null || true)" \
        '[1]' \
        "archived device family is iPhone only"
      require_equal \
        "$(plutil -extract HarcPrivacyPolicyURL raw -o - "$APP_INFO" 2>/dev/null || true)" \
        "$PUBLIC_PRIVACY_URL" \
        "archived privacy-policy URL"
      require_equal \
        "$(plutil -extract HarcRemoteRelayOrigin raw -o - "$APP_INFO" 2>/dev/null || true)" \
        "https://relay.adaptcontext.com" \
        "archived relay origin"
      require_equal \
        "$(plutil -extract ITSAppUsesNonExemptEncryption raw -o - "$APP_INFO" 2>/dev/null || true)" \
        "false" \
        "archived non-exempt encryption declaration"
      require_equal \
        "$(plutil -extract UIBackgroundModes json -o - "$APP_INFO" 2>/dev/null || true)" \
        '["audio"]' \
        "archived background mode is audio only"
      require_equal \
        "$(plutil -extract NSBonjourServices json -o - "$APP_INFO" 2>/dev/null || true)" \
        '["_harc._tcp"]' \
        "archived Bonjour service allowlist"
      for USAGE_KEY in NSMicrophoneUsageDescription NSCameraUsageDescription NSLocalNetworkUsageDescription; do
        require_nonempty \
          "$(plutil -extract "$USAGE_KEY" raw -o - "$APP_INFO" 2>/dev/null || true)" \
          "archived $USAGE_KEY"
      done
      require_equal \
        "$(plutil -extract CFBundleIcons.CFBundlePrimaryIcon.CFBundleIconName raw -o - "$APP_INFO" 2>/dev/null || true)" \
        "AppIcon" \
        "archived primary icon name"

      if [[ -f "$APP/PrivacyInfo.xcprivacy" ]]; then
        pass "privacy manifest is bundled in the archive"
        require_equal \
          "$(plutil -extract NSPrivacyTracking raw -expect bool -o - "$APP/PrivacyInfo.xcprivacy" 2>/dev/null || true)" \
          "false" \
          "archived privacy manifest tracking declaration"
        require_equal \
          "$(plutil -extract NSPrivacyCollectedDataTypes raw -expect array -o - "$APP/PrivacyInfo.xcprivacy" 2>/dev/null || true)" \
          "0" \
          "archived privacy manifest collected-data list is empty"
        ARCHIVE_TRACKING_DOMAIN_COUNT="$(plutil -extract NSPrivacyTrackingDomains raw -o - "$APP/PrivacyInfo.xcprivacy" 2>/dev/null || true)"
        if [[ -z "$ARCHIVE_TRACKING_DOMAIN_COUNT" || "$ARCHIVE_TRACKING_DOMAIN_COUNT" == "0" ]]; then
          pass "archived privacy manifest tracking-domain list is absent or empty"
        else
          fail "archived privacy manifest tracking-domain list must be absent or empty"
        fi
        require_mobile_privacy_manifest \
          "$APP/PrivacyInfo.xcprivacy" \
          "archived privacy manifest"
      else
        fail "privacy manifest is missing from the archived app"
      fi
      if [[ -f "$APP/Assets.car" ]]; then
        pass "compiled asset catalog is bundled in the archive"
      else
        fail "compiled asset catalog is missing from the archived app"
      fi
      if codesign --verify --deep --strict "$APP" >/dev/null 2>&1; then
        pass "archived app signature verifies"
      else
        fail "archived app signature does not verify"
      fi
      SIGNING_AUTHORITY="$(
        codesign -dvvv "$APP" 2>&1 \
          | awk -F= '/^Authority=/ { print substr($0, index($0, "=") + 1); exit }'
      )"
      require_nonempty "$SIGNING_AUTHORITY" "archived app signing authority"
      ARCHIVE_CDHASH="$(codesign -dvvv "$APP" 2>&1 | awk -F= '/^CDHash=/ { print $2; exit }')"
      require_nonempty "$ARCHIVE_CDHASH" "archived app signature CDHash"
      if [[ -n "$ARCHIVE_CDHASH" ]]; then
        evidence "archived app signature CDHash: $ARCHIVE_CDHASH"
      fi
      require_equal \
        "$(codesign_entitlement "$APP" "com.apple.developer.default-data-protection")" \
        "NSFileProtectionComplete" \
        "archived complete Data Protection entitlement"
      require_equal \
        "$(codesign_entitlement "$APP" "application-identifier")" \
        "$EXPECTED_TEAM_ID.com.harc.HarcMobile" \
        "archived application identifier entitlement"
      require_equal \
        "$(codesign_entitlement "$APP" "com.apple.developer.team-identifier")" \
        "$EXPECTED_TEAM_ID" \
        "archived team identifier entitlement"

      PROFILE="$APP/embedded.mobileprovision"
      if [[ -f "$PROFILE" ]]; then
        pass "archived provisioning profile is embedded"
        require_equal \
          "$(profile_value "$PROFILE" "Entitlements.application-identifier")" \
          "$EXPECTED_TEAM_ID.com.harc.HarcMobile" \
          "archived profile application identifier"
        require_equal \
          "$(profile_value "$PROFILE" "TeamIdentifier.0")" \
          "$EXPECTED_TEAM_ID" \
          "archived provisioning profile team"
        require_nonempty \
          "$(profile_value "$PROFILE" "UUID")" \
          "archived provisioning profile UUID"
        require_future_profile_date \
          "$(profile_value "$PROFILE" "ExpirationDate")" \
          "archived provisioning profile expiration"
      else
        fail "archived provisioning profile is missing"
      fi
      APP_BINARY="$APP/Harc"
      if [[ -f "$APP_BINARY" ]]; then
        require_equal "$(lipo -archs "$APP_BINARY")" "arm64" "archived application architecture"
        evidence "archived executable SHA-256: $(shasum -a 256 "$APP_BINARY" | awk '{ print $1 }')"
      else
        fail "archived application binary is missing"
      fi
    fi
  fi
fi

if [[ -n "$DISTRIBUTION_APP" ]]; then
  echo ""
  echo "==> Exported distribution-app preflight"
  if [[ ! -d "$DISTRIBUTION_APP" ]]; then
    fail "distribution app does not exist: $DISTRIBUTION_APP"
  else
    DISTRIBUTION_INFO="$DISTRIBUTION_APP/Info.plist"
    if [[ ! -f "$DISTRIBUTION_INFO" ]]; then
      fail "distribution app Info.plist is missing"
    else
      require_equal \
        "$(plutil -extract CFBundleIdentifier raw -o - "$DISTRIBUTION_INFO" 2>/dev/null || true)" \
        "com.harc.HarcMobile" \
        "distribution bundle identifier"
      require_equal \
        "$(plutil -extract CFBundleShortVersionString raw -o - "$DISTRIBUTION_INFO" 2>/dev/null || true)" \
        "$EXPECTED_VERSION" \
        "distribution marketing version"
      require_equal \
        "$(plutil -extract CFBundleVersion raw -o - "$DISTRIBUTION_INFO" 2>/dev/null || true)" \
        "$EXPECTED_BUILD" \
        "distribution build number"
      require_equal \
        "$(plutil -extract HarcBuildSHA raw -o - "$DISTRIBUTION_INFO" 2>/dev/null || true)" \
        "$EXPECTED_SOURCE_COMMIT" \
        "distribution source commit"
      require_widget_identity "$DISTRIBUTION_APP"
      require_equal \
        "$(plutil -extract MinimumOSVersion raw -o - "$DISTRIBUTION_INFO" 2>/dev/null || true)" \
        "26.0" \
        "distribution minimum iOS version"
      require_equal \
        "$(plutil -extract CFBundleSupportedPlatforms json -o - "$DISTRIBUTION_INFO" 2>/dev/null || true)" \
        '["iPhoneOS"]' \
        "distribution platform is iPhoneOS only"
      require_equal \
        "$(plutil -extract UIDeviceFamily json -o - "$DISTRIBUTION_INFO" 2>/dev/null || true)" \
        '[1]' \
        "distribution device family is iPhone only"
      require_equal \
        "$(plutil -extract CFBundleIcons.CFBundlePrimaryIcon.CFBundleIconName raw -o - "$DISTRIBUTION_INFO" 2>/dev/null || true)" \
        "AppIcon" \
        "distribution primary icon name"
      require_equal \
        "$(plutil -extract HarcPrivacyPolicyURL raw -o - "$DISTRIBUTION_INFO" 2>/dev/null || true)" \
        "$PUBLIC_PRIVACY_URL" \
        "distribution privacy-policy URL"
      require_equal \
        "$(plutil -extract HarcRemoteRelayOrigin raw -o - "$DISTRIBUTION_INFO" 2>/dev/null || true)" \
        "https://relay.adaptcontext.com" \
        "distribution relay origin"
      require_equal \
        "$(plutil -extract ITSAppUsesNonExemptEncryption raw -o - "$DISTRIBUTION_INFO" 2>/dev/null || true)" \
        "false" \
        "distribution non-exempt encryption declaration"
      require_equal \
        "$(plutil -extract UIBackgroundModes json -o - "$DISTRIBUTION_INFO" 2>/dev/null || true)" \
        '["audio"]' \
        "distribution background mode is audio only"
      require_equal \
        "$(plutil -extract NSBonjourServices json -o - "$DISTRIBUTION_INFO" 2>/dev/null || true)" \
        '["_harc._tcp"]' \
        "distribution Bonjour service allowlist"
      for USAGE_KEY in NSMicrophoneUsageDescription NSCameraUsageDescription NSLocalNetworkUsageDescription; do
        require_nonempty \
          "$(plutil -extract "$USAGE_KEY" raw -o - "$DISTRIBUTION_INFO" 2>/dev/null || true)" \
          "distribution $USAGE_KEY"
      done

      if [[ -f "$DISTRIBUTION_APP/PrivacyInfo.xcprivacy" ]]; then
        pass "privacy manifest is bundled in the distribution app"
        require_equal \
          "$(plutil -extract NSPrivacyTracking raw -expect bool -o - "$DISTRIBUTION_APP/PrivacyInfo.xcprivacy" 2>/dev/null || true)" \
          "false" \
          "distribution privacy manifest tracking declaration"
        require_equal \
          "$(plutil -extract NSPrivacyCollectedDataTypes raw -expect array -o - "$DISTRIBUTION_APP/PrivacyInfo.xcprivacy" 2>/dev/null || true)" \
          "0" \
          "distribution privacy manifest collected-data list is empty"
        DISTRIBUTION_TRACKING_DOMAIN_COUNT="$(plutil -extract NSPrivacyTrackingDomains raw -o - "$DISTRIBUTION_APP/PrivacyInfo.xcprivacy" 2>/dev/null || true)"
        if [[ -z "$DISTRIBUTION_TRACKING_DOMAIN_COUNT" || "$DISTRIBUTION_TRACKING_DOMAIN_COUNT" == "0" ]]; then
          pass "distribution privacy manifest tracking-domain list is absent or empty"
        else
          fail "distribution privacy manifest tracking-domain list must be absent or empty"
        fi
        require_mobile_privacy_manifest \
          "$DISTRIBUTION_APP/PrivacyInfo.xcprivacy" \
          "distribution privacy manifest"
      else
        fail "privacy manifest is missing from the distribution app"
      fi
      if [[ -f "$DISTRIBUTION_APP/Assets.car" ]]; then
        pass "compiled asset catalog is bundled in the distribution app"
      else
        fail "compiled asset catalog is missing from the distribution app"
      fi

      if codesign --verify --deep --strict "$DISTRIBUTION_APP" >/dev/null 2>&1; then
        pass "distribution app signature verifies"
      else
        fail "distribution app signature does not verify"
      fi
      DISTRIBUTION_AUTHORITY="$(
        codesign -dvvv "$DISTRIBUTION_APP" 2>&1 \
          | awk -F= '/^Authority=/ { print substr($0, index($0, "=") + 1); exit }'
      )"
      require_contains \
        "$DISTRIBUTION_AUTHORITY" \
        "Apple Distribution" \
        "distribution app certificate"
      DISTRIBUTION_CDHASH="$(codesign -dvvv "$DISTRIBUTION_APP" 2>&1 | awk -F= '/^CDHash=/ { print $2; exit }')"
      require_nonempty "$DISTRIBUTION_CDHASH" "distribution app signature CDHash"
      if [[ -n "$DISTRIBUTION_CDHASH" ]]; then
        evidence "distribution app signature CDHash: $DISTRIBUTION_CDHASH"
      fi

      DISTRIBUTION_GET_TASK_ALLOW="$(codesign_entitlement "$DISTRIBUTION_APP" "get-task-allow")"
      if [[ -z "$DISTRIBUTION_GET_TASK_ALLOW" || "$DISTRIBUTION_GET_TASK_ALLOW" == "false" ]]; then
        pass "distribution app is not debugger-entitled"
      else
        fail "distribution app must not contain get-task-allow=true"
      fi
      require_equal \
        "$(codesign_entitlement "$DISTRIBUTION_APP" "com.apple.developer.default-data-protection")" \
        "NSFileProtectionComplete" \
        "distribution complete Data Protection entitlement"
      require_equal \
        "$(codesign_entitlement "$DISTRIBUTION_APP" "application-identifier")" \
        "$EXPECTED_TEAM_ID.com.harc.HarcMobile" \
        "distribution application identifier entitlement"
      require_equal \
        "$(codesign_entitlement "$DISTRIBUTION_APP" "com.apple.developer.team-identifier")" \
        "$EXPECTED_TEAM_ID" \
        "distribution team identifier entitlement"

      DISTRIBUTION_PROFILE="$DISTRIBUTION_APP/embedded.mobileprovision"
      if [[ -f "$DISTRIBUTION_PROFILE" ]]; then
        pass "distribution provisioning profile is embedded"
        require_equal \
          "$(profile_value "$DISTRIBUTION_PROFILE" "Entitlements.application-identifier")" \
          "$EXPECTED_TEAM_ID.com.harc.HarcMobile" \
          "distribution profile application identifier"
        require_equal \
          "$(profile_value "$DISTRIBUTION_PROFILE" "TeamIdentifier.0")" \
          "$EXPECTED_TEAM_ID" \
          "distribution provisioning profile team"
        require_equal \
          "$(profile_value "$DISTRIBUTION_PROFILE" "Entitlements.get-task-allow")" \
          "false" \
          "distribution profile disables debugger attachment"
        require_nonempty \
          "$(profile_value "$DISTRIBUTION_PROFILE" "UUID")" \
          "distribution provisioning profile UUID"
        require_future_profile_date \
          "$(profile_value "$DISTRIBUTION_PROFILE" "ExpirationDate")" \
          "distribution provisioning profile expiration"
        DISTRIBUTION_DEVICE_COUNT="$(profile_value "$DISTRIBUTION_PROFILE" "ProvisionedDevices")"
        DISTRIBUTION_ALL_DEVICES="$(profile_value "$DISTRIBUTION_PROFILE" "ProvisionsAllDevices")"
        if [[ -z "$DISTRIBUTION_DEVICE_COUNT" && "$DISTRIBUTION_ALL_DEVICES" != "true" ]]; then
          pass "distribution provisioning profile is App Store scoped rather than device or enterprise scoped"
        else
          fail "distribution provisioning profile must not be device-bound or enterprise-wide"
        fi
      else
        fail "distribution provisioning profile is missing"
      fi

      DISTRIBUTION_BINARY="$DISTRIBUTION_APP/Harc"
      if [[ -f "$DISTRIBUTION_BINARY" ]]; then
        require_equal "$(lipo -archs "$DISTRIBUTION_BINARY")" "arm64" "distribution application architecture"
        evidence "distribution executable SHA-256: $(shasum -a 256 "$DISTRIBUTION_BINARY" | awk '{ print $1 }')"
      else
        fail "distribution application binary is missing"
      fi
    fi
  fi
fi

echo ""
if [[ "$FAILURES" -eq 0 ]]; then
  echo "Repository-side HarcMobile inputs passed; submission readiness is not implied."
else
  echo "Local HarcMobile App Store preflight has $FAILURES open item(s)."
fi
echo "Current candidate and open qualification gates:"
echo "  docs/evidence/harcmobile-current-candidate-readiness.md"
echo "Historical evidence retains its original source/artifact scope:"
echo "  docs/evidence/2026-08-09-harcmobile-app-store-readiness.md"

if [[ "$FAILURES" -ne 0 && "$REPORT_ONLY" -ne 1 ]]; then
  exit 1
fi
