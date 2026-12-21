#!/usr/bin/env bash
set -euo pipefail

# Build a notarizable Harc.app + DMG signed with the Developer ID identity.
# Counterpart to build-local.sh (which is ad-hoc signed and NOT notarizable).
#
# Produces: build/release-dist/Harc-<version>.dmg, ready for
#   xcrun notarytool submit <dmg> --keychain-profile harc-notary --wait
#   xcrun stapler staple <dmg>
#
# Requirements: "Developer ID Application" cert in the login keychain,
# network access (secure timestamps come from Apple's timestamp server).

cd "$(dirname "$0")/.."

IDENTITY="Developer ID Application: JAMES ELLIS LANE (63TNU5M7P4)"
TEAM_ID="63TNU5M7P4"
SCHEME="Harc"
CONFIG="Release"
DERIVED="${HARC_RELEASE_DERIVED:-build/release-derived}"
DIST="${HARC_RELEASE_DIST:-build/release-dist}"
APP_NAME="Harc.app"
source scripts/build-concurrency.sh
harc_configure_build_jobs
STAGING="$(mktemp -d /private/tmp/harc-release.XXXXXX)"
KEEP_STAGING="${HARC_KEEP_STAGING:-0}"
VERIFY_MOUNT=""

cleanup() {
  if [[ -n "$VERIFY_MOUNT" ]]; then
    /usr/bin/hdiutil detach "$VERIFY_MOUNT" >/dev/null 2>&1 || true
    rmdir "$VERIFY_MOUNT" >/dev/null 2>&1 || true
  fi

  if [[ "$KEEP_STAGING" != "1" ]]; then
    rm -rf "$STAGING"
  fi
}
trap cleanup EXIT

if [[ "$KEEP_STAGING" == "1" ]]; then
  echo "==> Preserving release staging at $STAGING"
fi

validate_release_output() {
  local value="$1"
  local default_value="$2"
  local variable_name="$3"
  local resolved

  if [[ "$value" == "$default_value" ]]; then
    printf '%s\n' "$value"
    return
  fi
  if [[ "$value" != /* ]]; then
    echo "error: $variable_name must be $default_value or an approved absolute path" >&2
    return 1
  fi
  resolved="$(/usr/bin/python3 - "$value" <<'PY'
import pathlib
import sys

print(pathlib.Path(sys.argv[1]).resolve(strict=False))
PY
)"
  case "$resolved" in
    /private/tmp/*|/Volumes/MacMiniSDD/HarcBuilds/*)
      printf '%s\n' "$resolved"
      ;;
    *)
      echo "error: $variable_name must resolve below /private/tmp or /Volumes/MacMiniSDD/HarcBuilds" >&2
      return 1
      ;;
  esac
}

DERIVED="$(validate_release_output "$DERIVED" build/release-derived HARC_RELEASE_DERIVED)"
DIST="$(validate_release_output "$DIST" build/release-dist HARC_RELEASE_DIST)"

MAC_VERSION="$(/usr/bin/python3 -B scripts/harc_release_identity.py macos)"
read -r VERSION BUILD <<< "$MAC_VERSION"

SOURCE_SHA="$(git rev-parse HEAD)"
SOURCE_STATUS="$(git status --porcelain=v1 --untracked-files=all)"
if [[ ! "$SOURCE_SHA" =~ ^[0-9a-f]{40}$ ]]; then
  echo "error: release source commit is not a full 40-character SHA" >&2
  exit 1
fi
if [[ -n "$SOURCE_STATUS" ]]; then
  echo "error: release builds require a clean source tree" >&2
  printf '%s\n' "$SOURCE_STATUS" >&2
  exit 1
fi

rm -rf "$DIST"
mkdir -p "$DIST"

# Build package products without Xcode's intermediate signing. File-provider
# metadata can be attached to generated SwiftPM resource bundles between their
# copy and CodeSign phases, which makes Xcode reject otherwise valid build
# output. The authoritative release signature is applied below, inside-out,
# with hardened runtime and secure timestamps before the DMG is created.
echo "==> Building $SCHEME $VERSION ($CONFIG, unsigned intermediates)"
harc_xcodebuild \
  -skipMacroValidation \
  -skipPackagePluginValidation \
  -project Harc.xcodeproj \
  -scheme "$SCHEME" \
  -configuration "$CONFIG" \
  -destination 'generic/platform=macOS' \
  -derivedDataPath "$DERIVED" \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="$IDENTITY" \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  HARC_BUILD_SHA="$SOURCE_SHA" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=NO \
  build

APP_SRC="$DERIVED/Build/Products/$CONFIG/$APP_NAME"
APP_DST="$STAGING/$APP_NAME"

if [[ ! -d "$APP_SRC" ]]; then
  echo "error: build succeeded but $APP_SRC is missing" >&2
  exit 1
fi

if [[ "$(plutil -extract CFBundleShortVersionString raw -o - "$APP_SRC/Contents/Info.plist")" != "$VERSION" ||
      "$(plutil -extract CFBundleVersion raw -o - "$APP_SRC/Contents/Info.plist")" != "$BUILD" ]]; then
  echo "error: built Mac app does not match $VERSION ($BUILD)" >&2
  exit 1
fi

PACKAGED_SOURCE_SHA="$(plutil -extract HarcBuildSHA raw -o - "$APP_SRC/Contents/Info.plist" 2>/dev/null || true)"
if [[ "$PACKAGED_SOURCE_SHA" != "$SOURCE_SHA" ]]; then
  echo "error: built app source commit '$PACKAGED_SOURCE_SHA' does not match '$SOURCE_SHA'" >&2
  exit 1
fi

for BIN in Harc harc-stt harc-mcp; do
  ARCHS_FOUND="$(/usr/bin/lipo -archs "$APP_SRC/Contents/MacOS/$BIN")"
  if [[ "$ARCHS_FOUND" != "arm64" ]]; then
    echo "error: expected arm64-only $BIN binary, got: $ARCHS_FOUND" >&2
    exit 1
  fi
done

cp -R "$APP_SRC" "$APP_DST"

# Finder/file-provider attributes are not part of the app and make codesign
# reject otherwise identical bytes. Strip them from the staged copy only.
xattr -cr "$APP_DST"

# Notarization requires hardened runtime AND a secure timestamp on every
# nested Mach-O. Xcode's incremental build signing and build-daemon.sh both
# omit --timestamp, so re-sign everything here, inside-out (nested code must
# be sealed before its container).
echo "==> Re-signing inside-out (hardened runtime + secure timestamps)"

SPARKLE="$APP_DST/Contents/Frameworks/Sparkle.framework"
if [[ -d "$SPARKLE" ]]; then
  for NESTED in \
    "$SPARKLE/Versions/B/XPCServices/Downloader.xpc" \
    "$SPARKLE/Versions/B/XPCServices/Installer.xpc" \
    "$SPARKLE/Versions/B/Autoupdate" \
    "$SPARKLE/Versions/B/Updater.app"; do
    if [[ -e "$NESTED" ]]; then
      codesign --force --options runtime --timestamp --sign "$IDENTITY" "$NESTED"
    fi
  done
  codesign --force --options runtime --timestamp --sign "$IDENTITY" "$SPARKLE"
fi

# Any other embedded frameworks/dylibs/XPCs (deepest first).
find "$APP_DST/Contents/Frameworks" -depth \
  \( -name "*.framework" -o -name "*.dylib" -o -name "*.xpc" \) -print0 2>/dev/null |
  while IFS= read -r -d '' ITEM; do
    [[ "$ITEM" == "$SPARKLE"* ]] && continue
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$ITEM"
  done

codesign --force --options runtime --timestamp --sign "$IDENTITY" \
  "$APP_DST/Contents/MacOS/harc-stt"

codesign --force --options runtime --timestamp --sign "$IDENTITY" \
  --identifier com.harc.Harc.mcp \
  "$APP_DST/Contents/MacOS/harc-mcp"

codesign --force --options runtime --timestamp \
  --entitlements HarcApp/Harc.entitlements \
  --sign "$IDENTITY" \
  "$APP_DST"

echo "==> Verifying signature"
codesign --verify --deep --strict --verbose=2 "$APP_DST"

MCP_SIGNING_INFO="$(codesign -d --verbose=4 \
  "$APP_DST/Contents/MacOS/harc-mcp" 2>&1)"
if [[ "$MCP_SIGNING_INFO" != *$'Identifier=com.harc.Harc.mcp\n'* ]]; then
  echo "error: embedded harc-mcp does not have its required identifier" >&2
  exit 1
fi
APP_TEAM="$(codesign -d --verbose=4 "$APP_DST" 2>&1 | \
  sed -n 's/^TeamIdentifier=//p')"
MCP_TEAM="$(printf '%s\n' "$MCP_SIGNING_INFO" | \
  sed -n 's/^TeamIdentifier=//p')"
if [[ -z "$APP_TEAM" || "$MCP_TEAM" != "$APP_TEAM" ]]; then
  echo "error: Harc and harc-mcp must share one non-empty Team Identifier" >&2
  exit 1
fi

echo "==> Building DMG"
DMG_STAGE="$STAGING/Harc-$VERSION.dmg"
DMG_PATH="$DIST/Harc-$VERSION.dmg"
/usr/bin/hdiutil create \
  -volname "Harc" \
  -srcfolder "$APP_DST" \
  -ov \
  -format UDZO \
  "$DMG_STAGE"

# Keep app signing outside Documents/iCloud-backed paths. The disk image itself
# is signed only after copying into release-dist, because copying an already
# signed image through File Provider can invalidate the embedded image seal.
cp "$DMG_STAGE" "$DMG_PATH"
xattr -c "$DMG_PATH"
codesign --force --timestamp --sign "$IDENTITY" "$DMG_PATH"

codesign --verify --verbose=2 "$DMG_PATH"
/usr/bin/hdiutil verify "$DMG_PATH"

# Verify the app after the filesystem round trip, not only the staged source.
# A valid outer DMG signature does not prove that its embedded app still has a
# valid resource seal and complete nested-code signatures.
echo "==> Verifying packaged app"
VERIFY_MOUNT="$(mktemp -d /private/tmp/harc-release-verify.XXXXXX)"
/usr/bin/hdiutil attach \
  -readonly \
  -nobrowse \
  -mountpoint "$VERIFY_MOUNT" \
  "$DMG_PATH" >/dev/null

PACKAGED_APP="$VERIFY_MOUNT/$APP_NAME"
if [[ ! -d "$PACKAGED_APP" ]]; then
  echo "error: packaged DMG does not contain $APP_NAME at its root" >&2
  exit 1
fi
codesign --verify --deep --strict --verbose=2 "$PACKAGED_APP"

/usr/bin/hdiutil detach "$VERIFY_MOUNT" >/dev/null
rmdir "$VERIFY_MOUNT"
VERIFY_MOUNT=""

echo ""
echo "Built: $APP_DST (packaged in DMG)"
echo "DMG:   $DMG_PATH"
echo "Source: $SOURCE_SHA"
echo ""
echo "Next:"
echo "  xcrun notarytool submit $DMG_PATH --keychain-profile harc-notary --wait"
echo "  xcrun stapler staple $DMG_PATH"
echo "  ./scripts/verify-release.sh $VERSION <build> $DMG_PATH"
