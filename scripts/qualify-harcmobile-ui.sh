#!/usr/bin/env bash
set -euo pipefail

# Run the HarcMobile UI qualification bundle against one explicit destination
# and retain enough provenance to reproduce or reject the result. Ordinary app
# storage is never copied or modified by this script; the UI tests themselves
# use Debug-only, UUID-scoped roots.
#
# Usage:
#   ./scripts/qualify-harcmobile-ui.sh \
#     --destination-id <UDID> \
#     --platform simulator|physical \
#     --output-dir <new-directory> \
#     [--derived-data-path <new-directory>] \
#     [--development-team <10-character-team-id>] \
#     [--diagnostic-bundle-suffix <suffix>] \
#     [--diagnostic-test-case <Class/method>] \
#     [--attempts 1-3] \
#     [--allow-dirty-diagnostic]

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DESTINATION_ID=""
PLATFORM=""
OUTPUT_DIR=""
DERIVED_DATA_PATH=""
DIAGNOSTIC_BUNDLE_SUFFIX=""
DIAGNOSTIC_TEST_CASE=""
ALLOW_DIRTY=0
ATTEMPTS=0
DEVELOPMENT_TEAM="${HARC_DEVELOPMENT_TEAM:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --destination-id)
      [[ $# -ge 2 ]] || { echo "error: --destination-id requires a value" >&2; exit 64; }
      DESTINATION_ID="$2"
      shift 2
      ;;
    --platform)
      [[ $# -ge 2 ]] || { echo "error: --platform requires a value" >&2; exit 64; }
      PLATFORM="$2"
      shift 2
      ;;
    --output-dir)
      [[ $# -ge 2 ]] || { echo "error: --output-dir requires a value" >&2; exit 64; }
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --derived-data-path)
      [[ $# -ge 2 ]] || { echo "error: --derived-data-path requires a value" >&2; exit 64; }
      DERIVED_DATA_PATH="$2"
      shift 2
      ;;
    --diagnostic-bundle-suffix)
      [[ $# -ge 2 ]] || { echo "error: --diagnostic-bundle-suffix requires a value" >&2; exit 64; }
      DIAGNOSTIC_BUNDLE_SUFFIX="$2"
      shift 2
      ;;
    --diagnostic-test-case)
      [[ $# -ge 2 ]] || { echo "error: --diagnostic-test-case requires a value" >&2; exit 64; }
      DIAGNOSTIC_TEST_CASE="$2"
      shift 2
      ;;
    --attempts)
      [[ $# -ge 2 ]] || { echo "error: --attempts requires a value" >&2; exit 64; }
      ATTEMPTS="$2"
      shift 2
      ;;
    --development-team)
      [[ $# -ge 2 ]] || { echo "error: --development-team requires a value" >&2; exit 64; }
      DEVELOPMENT_TEAM="$2"
      shift 2
      ;;
    --allow-dirty-diagnostic)
      ALLOW_DIRTY=1
      shift
      ;;
    *)
      echo "usage: $0 --destination-id <UDID> --platform simulator|physical --output-dir <new-directory> [--development-team <team-id>] [--derived-data-path <cache>] [--diagnostic-bundle-suffix <suffix>] [--diagnostic-test-case <Class/testMethod>] [--attempts 1-3] [--allow-dirty-diagnostic]" >&2
      exit 64
      ;;
  esac
done

if [[ -z "$DESTINATION_ID" || -z "$PLATFORM" || -z "$OUTPUT_DIR" ]]; then
  echo "error: --destination-id, --platform, and --output-dir are required" >&2
  exit 64
fi
if [[ "$PLATFORM" != "simulator" && "$PLATFORM" != "physical" ]]; then
  echo "error: --platform must be simulator or physical" >&2
  exit 64
fi
if [[ -n "$DIAGNOSTIC_BUNDLE_SUFFIX" ]]; then
  if [[ ! "$DIAGNOSTIC_BUNDLE_SUFFIX" =~ ^[A-Za-z][A-Za-z0-9]*$ || "$ALLOW_DIRTY" -ne 1 ]]; then
    echo "error: diagnostic bundle suffix must be alphanumeric and requires --allow-dirty-diagnostic" >&2
    exit 64
  fi
fi
if [[ -n "$DIAGNOSTIC_TEST_CASE" ]]; then
  if [[ ! "$DIAGNOSTIC_TEST_CASE" =~ ^[A-Za-z][A-Za-z0-9_]+/test[A-Za-z0-9_]+$ || "$ALLOW_DIRTY" -ne 1 ]]; then
    echo "error: a diagnostic test case must be Class/testMethod and requires --allow-dirty-diagnostic" >&2
    exit 64
  fi
fi
TEST_SELECTION="HarcMobileUITests${DIAGNOSTIC_TEST_CASE:+/$DIAGNOSTIC_TEST_CASE}"
EVIDENCE_MODE=diagnostic
if [[ "$PLATFORM" == physical && "$ALLOW_DIRTY" -eq 0 ]]; then
  EVIDENCE_MODE=physical-ui
fi
if [[ "$PLATFORM" == "physical" && ! "$DEVELOPMENT_TEAM" =~ ^[A-Z0-9]{10}$ ]]; then
  echo "error: physical qualification requires --development-team with a 10-character Apple team ID" >&2
  exit 64
fi
if [[ ! "$ATTEMPTS" =~ ^[0-3]$ ]]; then
  echo "error: --attempts must be an integer from 1 through 3" >&2
  exit 64
fi
if [[ "$ATTEMPTS" -eq 0 ]]; then
  if [[ "$PLATFORM" == "physical" ]]; then
    ATTEMPTS=3
  else
    ATTEMPTS=1
  fi
fi
if [[ ! "$ATTEMPTS" =~ ^[1-3]$ ]]; then
  echo "error: --attempts must be an integer from 1 through 3" >&2
  exit 64
fi
if [[ -e "$OUTPUT_DIR" ]]; then
  echo "error: output path already exists: $OUTPUT_DIR" >&2
  exit 1
fi
if [[ -n "$DERIVED_DATA_PATH" && -e "$DERIVED_DATA_PATH" && "$ALLOW_DIRTY" -ne 1 ]]; then
  echo "error: derived data path already exists: $DERIVED_DATA_PATH" >&2
  exit 1
fi
if [[ -n "$DERIVED_DATA_PATH" && "$DERIVED_DATA_PATH" != /* ]]; then
  echo "error: derived data path must be absolute: $DERIVED_DATA_PATH" >&2
  exit 1
fi

for TOOL in git xcodebuild xcrun shasum ditto; do
  command -v "$TOOL" >/dev/null 2>&1 || {
    echo "error: required tool is unavailable: $TOOL" >&2
    exit 1
  }
done

AVAILABLE_GIB="$(df -Pk "$REPO_ROOT" | awk 'NR == 2 { print int($4 / 1024 / 1024) }')"
BUILD_VOLUME="$REPO_ROOT"
if [[ -n "$DERIVED_DATA_PATH" && -d "$DERIVED_DATA_PATH" ]]; then
  BUILD_VOLUME="$DERIVED_DATA_PATH"
fi
BUILD_AVAILABLE_GIB="$(df -Pk "$BUILD_VOLUME" | awk 'NR == 2 { print int($4 / 1024 / 1024) }')"
if [[ "$AVAILABLE_GIB" -lt 5 || "$BUILD_AVAILABLE_GIB" -lt 8 ]]; then
  echo "error: qualification requires 5 GiB on the source volume and 8 GiB of starting headroom on the build volume" >&2
  exit 1
fi
if [[ -n "$DERIVED_DATA_PATH" ]]; then
  DERIVED_DATA_PARENT="$(dirname "$DERIVED_DATA_PATH")"
  [[ -d "$DERIVED_DATA_PARENT" ]] || {
    echo "error: derived data parent does not exist: $DERIVED_DATA_PARENT" >&2
    exit 1
  }
  DERIVED_AVAILABLE_GIB="$(df -Pk "$DERIVED_DATA_PARENT" | awk 'NR == 2 { print int($4 / 1024 / 1024) }')"
  if [[ "$DERIVED_AVAILABLE_GIB" -lt 8 ]]; then
    echo "error: derived data filesystem has ${DERIVED_AVAILABLE_GIB} GiB free; qualification requires 8 GiB of starting headroom" >&2
    exit 1
  fi
fi

cd "$REPO_ROOT"
SOURCE_HEAD="$(git rev-parse HEAD)"
SOURCE_STATUS="$(git status --porcelain=v1 --untracked-files=all)"
SOURCE_FILE_LIST="$(git ls-files --cached --others --exclude-standard | LC_ALL=C sort)"
if [[ -n "$SOURCE_STATUS" && "$ALLOW_DIRTY" -ne 1 ]]; then
  echo "error: qualification requires a clean tree; use --allow-dirty-diagnostic only for non-release evidence" >&2
  exit 1
fi

mkdir -p "$OUTPUT_DIR"
XCODE_DERIVED_DATA_OPTIONS=()
if [[ -n "$DERIVED_DATA_PATH" ]]; then
  # Only explicit diagnostic runs may reuse a cache; release qualification
  # continues to require a fresh directory, as checked above.
  mkdir -p "$DERIVED_DATA_PATH"
  XCODE_DERIVED_DATA_OPTIONS=(-derivedDataPath "$DERIVED_DATA_PATH")
fi
SOURCE_MANIFEST="$OUTPUT_DIR/source-files.sha256"
while IFS= read -r SOURCE_FILE; do
  [[ -n "$SOURCE_FILE" ]] || continue
  shasum -a 256 "$SOURCE_FILE"
done <<< "$SOURCE_FILE_LIST" > "$SOURCE_MANIFEST"
SOURCE_FINGERPRINT="$(shasum -a 256 "$SOURCE_MANIFEST" | awk '{ print $1 }')"

printf '%s\n' "$SOURCE_STATUS" > "$OUTPUT_DIR/source-status.txt"
git diff --binary HEAD > "$OUTPUT_DIR/source.patch"
{
  echo "head=$SOURCE_HEAD"
  echo "source_manifest_sha256=$SOURCE_FINGERPRINT"
  echo "tree_clean=$([[ -z "$SOURCE_STATUS" ]] && echo true || echo false)"
  echo "evidence_mode=$EVIDENCE_MODE"
  echo "diagnostic_dirty_tree=$([[ "$ALLOW_DIRTY" -eq 1 ]] && echo true || echo false)"
  echo "diagnostic_bundle_suffix=$DIAGNOSTIC_BUNDLE_SUFFIX"
  echo "test_selection=$TEST_SELECTION"
} > "$OUTPUT_DIR/source-identity.txt"

STARTED_AT="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
XCODE_STATUS=1
SELECTED_ATTEMPT=0
RESULT_BUNDLE=""
PHYSICAL_UI_QUALIFIED=false

# CoreDevice can fail before launching a single UI test while enabling physical
# automation. xcresulttool reports that runner-initialization failure as one
# failed "test", so classify it by its runner-only failure payload instead of
# trusting totalTestCount. It is infrastructure noise only when a bounded retry
# executes the actual suite. A runner-only result can never pass this script.
for ATTEMPT in $(seq 1 "$ATTEMPTS"); do
  ATTEMPT_BUNDLE="$OUTPUT_DIR/HarcMobileUITests-attempt-${ATTEMPT}.xcresult"
  ATTEMPT_LOG="$OUTPUT_DIR/xcodebuild-attempt-${ATTEMPT}.log"
  ATTEMPT_SUMMARY="$OUTPUT_DIR/test-summary-attempt-${ATTEMPT}.json"
  SIGNING_OPTIONS=()
  if [[ "$PLATFORM" == "physical" ]]; then
    SIGNING_OPTIONS+=(DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM")
  fi
  if [[ -n "$DIAGNOSTIC_BUNDLE_SUFFIX" ]]; then
    SIGNING_OPTIONS+=(HARC_DIAGNOSTIC_SUFFIX=".$DIAGNOSTIC_BUNDLE_SUFFIX" "HARC_MOBILE_DISPLAY_NAME=Harc Tide Test")
  fi
  # Keep test logs, screenshots and xcresult evidence, but avoid the optional
  # system-wide sysdiagnose in diagnostic iterations. CoreSimulator's collector
  # can stall for ten minutes after the tests have already finished.
  DIAGNOSTIC_COLLECTION="on-failure"
  if [[ "$ALLOW_DIRTY" -eq 1 ]]; then
    DIAGNOSTIC_COLLECTION="never"
  fi
  source "$REPO_ROOT/scripts/build-concurrency.sh"
  harc_configure_build_jobs
  set +e
  # Guard both optional arrays: Bash 3.2 treats an empty array as unbound
  # under nounset. The guarded expansions add no argument when empty.
  harc_xcodebuild \
    -project Harc.xcodeproj \
    -scheme HarcMobile \
    -configuration Debug \
    -destination "id=$DESTINATION_ID" \
    ${XCODE_DERIVED_DATA_OPTIONS[@]+"${XCODE_DERIVED_DATA_OPTIONS[@]}"} \
    -parallel-testing-enabled NO \
    -collect-test-diagnostics "$DIAGNOSTIC_COLLECTION" \
    -test-timeouts-enabled YES \
    -default-test-execution-time-allowance 180 \
    -maximum-test-execution-time-allowance 300 \
    HARC_BUILD_SHA="$SOURCE_HEAD" \
    ${SIGNING_OPTIONS[@]+"${SIGNING_OPTIONS[@]}"} \
    -resultBundlePath "$ATTEMPT_BUNDLE" \
    "-only-testing:$TEST_SELECTION" \
    test 2>&1 | tee "$ATTEMPT_LOG"
  ATTEMPT_STATUS="${PIPESTATUS[0]}"
  XCODE_STATUS="$ATTEMPT_STATUS"
  set -e

  SUMMARY_STATUS=1
  if [[ -d "$ATTEMPT_BUNDLE" ]]; then
    SUMMARY_STATUS=0
    xcrun xcresulttool get test-results summary \
      --path "$ATTEMPT_BUNDLE" \
      --compact > "$ATTEMPT_SUMMARY" \
      2> "$OUTPUT_DIR/test-summary-attempt-${ATTEMPT}-error.txt" \
      || SUMMARY_STATUS=$?
  fi
  COUNTS="$(/usr/bin/python3 -c '
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
try:
    summary = json.loads(path.read_text())
    counts = [summary[key] for key in ("totalTestCount", "passedTests", "failedTests")]
    skipped = summary["skippedTests"]
    if any(type(value) is not int or value < 0 for value in [*counts, skipped]):
        raise ValueError("Invalid test count")
    total, passed, failed = counts
    if passed + failed + skipped != total:
        raise ValueError("Inconsistent test counts")
    if (summary.get("result") != "Passed" or type(summary.get("expectedFailures")) is not int
            or summary["expectedFailures"] != 0 or summary.get("testFailures") != []):
        raise ValueError("Result is not a passing test attempt")
    print(total, passed, failed, skipped)
except Exception:
    print("0 0 0 0")
' "$ATTEMPT_SUMMARY")"
  read -r TOTAL_TESTS PASSED_TESTS FAILED_TESTS SKIPPED_TESTS <<< "$COUNTS"
  ATTEMPT_RECORD="$OUTPUT_DIR/attempt-${ATTEMPT}.txt"
  {
    echo "attempt=$ATTEMPT"
    echo "xcode_status=$ATTEMPT_STATUS"
    echo "summary_export_status=$SUMMARY_STATUS"
    echo "total_tests=$TOTAL_TESTS"
    echo "passed_tests=$PASSED_TESTS"
    echo "failed_tests=$FAILED_TESTS"
    echo "skipped_tests=$SKIPPED_TESTS"
  } > "$ATTEMPT_RECORD"
  if [[ "$SUMMARY_STATUS" -ne 0 ]]; then
    break
  fi

  if [[ "$ATTEMPT_STATUS" -eq 0 && "$TOTAL_TESTS" -gt 0 && "$PASSED_TESTS" -gt 0 && "$FAILED_TESTS" -eq 0 ]]; then
    # Only count case-level evidence from this exact successful attempt.
    # Missing coverage is deterministic and never eligible for startup retry.
    if [[ "$EVIDENCE_MODE" == physical-ui ]]; then
      ATTEMPT_TREE="$OUTPUT_DIR/test-tree-attempt-${ATTEMPT}.json"
      if ! xcrun xcresulttool get test-results tests --path "$ATTEMPT_BUNDLE" --compact \
          > "$ATTEMPT_TREE" 2> "$OUTPUT_DIR/test-tree-attempt-${ATTEMPT}-error.txt"; then
        echo "physical_ui_check=tree_export_failed" >> "$ATTEMPT_RECORD"
        echo "error: could not export physical UI test tree" >&2
        break
      fi
      if ! /usr/bin/python3 "$REPO_ROOT/scripts/check-harcmobile-physical-ui.py" \
          "$ATTEMPT_TREE" "$PASSED_TESTS" "$SKIPPED_TESTS" \
          > "$OUTPUT_DIR/physical-ui-attempt-${ATTEMPT}.json"; then
        echo "physical_ui_check=failed" >> "$ATTEMPT_RECORD"
        break
      fi
      echo "physical_ui_check=passed" >> "$ATTEMPT_RECORD"
      PHYSICAL_UI_QUALIFIED=true
    fi
    XCODE_STATUS=0
    SELECTED_ATTEMPT="$ATTEMPT"
    RESULT_BUNDLE="$ATTEMPT_BUNDLE"
    cp -p "$ATTEMPT_SUMMARY" "$OUTPUT_DIR/test-summary.json"
    break
  fi

  RETRYABLE_AUTOMATION_STARTUP=0
  RUNNER_STARTUP_ONLY="$(/usr/bin/python3 -c '
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
try:
    summary = json.loads(path.read_text())
    failures = summary.get("testFailures", [])
    runner_only = (
        int(summary.get("passedTests", 0)) == 0
        and int(summary.get("skippedTests", 0)) == 0
        and len(failures) > 0
        and all(
            "HarcMobileUITests-Runner" in str(failure.get("testName", ""))
            and "Timed out while enabling automation mode" in str(failure.get("failureText", ""))
            for failure in failures
        )
    )
    print(1 if runner_only else 0)
except Exception:
    print(0)
' "$ATTEMPT_SUMMARY")"
  if [[ "$PLATFORM" == "physical" && "$RUNNER_STARTUP_ONLY" -eq 1 ]] && \
    grep -Fqi 'Timed out while enabling automation mode' "$ATTEMPT_LOG"; then
    RETRYABLE_AUTOMATION_STARTUP=1
  fi
  echo "runner_startup_only=$RUNNER_STARTUP_ONLY" \
    >> "$OUTPUT_DIR/attempt-${ATTEMPT}.txt"
  echo "retryable_automation_startup=$RETRYABLE_AUTOMATION_STARTUP" \
    >> "$OUTPUT_DIR/attempt-${ATTEMPT}.txt"
  if [[ "$RETRYABLE_AUTOMATION_STARTUP" -ne 1 ]]; then
    break
  fi
done

ENDED_AT="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
# A successful build/test process alone does not establish executed tests.
# Preserve its raw status, but fail the wrapper if no passing attempt qualified.
QUALIFICATION_STATUS="$XCODE_STATUS"
if [[ "$SELECTED_ATTEMPT" -eq 0 && "$QUALIFICATION_STATUS" -eq 0 ]]; then
  QUALIFICATION_STATUS=1
fi
if [[ "$SELECTED_ATTEMPT" -gt 0 && -d "$RESULT_BUNDLE" ]]; then
  ditto -c -k --sequesterRsrc --keepParent \
    "$RESULT_BUNDLE" "$OUTPUT_DIR/HarcMobileUITests.xcresult.zip"
  shasum -a 256 "$OUTPUT_DIR/HarcMobileUITests.xcresult.zip" \
    > "$OUTPUT_DIR/HarcMobileUITests.xcresult.zip.sha256"
fi

if [[ "$PLATFORM" == "physical" ]]; then
  xcrun devicectl device info details --device "$DESTINATION_ID" \
    > "$OUTPUT_DIR/device-info.txt" 2>&1 || true
else
  {
    echo "udid=$DESTINATION_ID"
    echo "model_identifier=$(xcrun simctl getenv "$DESTINATION_ID" SIMULATOR_MODEL_IDENTIFIER 2>/dev/null || true)"
    echo "runtime_version=$(xcrun simctl getenv "$DESTINATION_ID" SIMULATOR_RUNTIME_VERSION 2>/dev/null || true)"
    echo "runtime_build=$(xcrun simctl getenv "$DESTINATION_ID" SIMULATOR_RUNTIME_BUILD_VERSION 2>/dev/null || true)"
  } > "$OUTPUT_DIR/device-info.txt"
fi

{
  echo "started_at=$STARTED_AT"
  echo "ended_at=$ENDED_AT"
  echo "platform=$PLATFORM"
  echo "evidence_mode=$EVIDENCE_MODE"
  echo "physical_ui_qualified=$PHYSICAL_UI_QUALIFIED"
  echo "destination_id=$DESTINATION_ID"
  echo "development_team=$DEVELOPMENT_TEAM"
  echo "maximum_attempts=$ATTEMPTS"
  echo "selected_attempt=$SELECTED_ATTEMPT"
  echo "xcode_status=$XCODE_STATUS"
  echo "qualification_status=$QUALIFICATION_STATUS"
  echo "result_bundle=$RESULT_BUNDLE"
  echo "derived_data_path=$DERIVED_DATA_PATH"
  echo "source_head=$SOURCE_HEAD"
  echo "source_manifest_sha256=$SOURCE_FINGERPRINT"
  echo "test_selection=$TEST_SELECTION"
  echo "system_diagnostics=$DIAGNOSTIC_COLLECTION"
  echo "diagnostic_dirty_tree=$([[ "$ALLOW_DIRTY" -eq 1 ]] && echo true || echo false)"
} > "$OUTPUT_DIR/qualification.txt"

echo ""
echo "Evidence: $OUTPUT_DIR"
echo "Source manifest SHA-256: $SOURCE_FINGERPRINT"
echo "xcodebuild status: $XCODE_STATUS"
echo "Wrapper status: $QUALIFICATION_STATUS ($EVIDENCE_MODE)"
echo "Physical UI qualified: $PHYSICAL_UI_QUALIFIED"
exit "$QUALIFICATION_STATUS"
