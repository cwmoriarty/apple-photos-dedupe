#!/usr/bin/env bash
# Build universal (arm64 + x86_64) apple-photos-dedupe.app, sign with Developer ID,
# notarize & staple via App Store Connect API key, and output dist/ ZIP + DMG.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

source "$ROOT/version.env"

APPLE_KEYS_DIR="${APPLE_KEYS_DIR:-$HOME/Documents/dev/AppleKeys}"
if [[ -f "${APPLE_KEYS_DIR}/apple-signing.env" ]]; then
  # shellcheck source=/dev/null
  source "${APPLE_KEYS_DIR}/apple-signing.env"
fi

APP_NAME=${APP_NAME:-apple-photos-dedupe}
BUNDLE_ID=${BUNDLE_ID:-com.cwmoriarty.apple-photos-dedupe}
ARCHES=${ARCHES:-"arm64 x86_64"}
DIST_DIR="$ROOT/dist"
mkdir -p "$DIST_DIR"

ZIP_PATH="$DIST_DIR/${APP_NAME}-${MARKETING_VERSION}.zip"
DMG_PATH="$DIST_DIR/${APP_NAME}-${MARKETING_VERSION}.dmg"

TMP_DIR="$(mktemp -d)"
KC="${TMP_DIR}/signing.keychain-db"
KPW="$(openssl rand -hex 16)"
ORIG_KCS=()
while IFS= read -r kc_line; do
  kc_trimmed="$(printf '%s' "$kc_line" | sed -E 's/^[[:space:]]*"?//; s/"?[[:space:]]*$//')"
  if [[ -n "$kc_trimmed" ]]; then
    ORIG_KCS+=("$kc_trimmed")
  fi
done < <(security list-keychains -d user)

cleanup() {
  if [[ ${#ORIG_KCS[@]} -gt 0 ]]; then
    security list-keychains -d user -s "${ORIG_KCS[@]}" >/dev/null 2>&1 || true
  fi
  security delete-keychain "${KC}" >/dev/null 2>&1 || true
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

# Import Developer ID cert + key into an ephemeral keychain if provided via AppleKeys.
if [[ -n "${DEVID_PRIVATE_KEY:-}" && -f "${DEVID_PRIVATE_KEY}" ]]; then
  security create-keychain -p "${KPW}" "${KC}"
  security set-keychain-settings -lut 3600 "${KC}"
  security unlock-keychain -p "${KPW}" "${KC}"
  security import "${DEVID_INTERMEDIATE}" -k "${KC}" -T /usr/bin/codesign >/dev/null
  security import "${DEVID_CERT}" -k "${KC}" -T /usr/bin/codesign >/dev/null
  security import "${DEVID_PRIVATE_KEY}" -k "${KC}" -T /usr/bin/codesign >/dev/null
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "${KPW}" "${KC}" >/dev/null
  security list-keychains -d user -s "${KC}" "${ORIG_KCS[@]}"
fi

if [[ -z "${APP_IDENTITY:-}" ]]; then
  echo "Error: APP_IDENTITY not set and no AppleKeys/apple-signing.env found." >&2
  exit 1
fi

ARCHES="$ARCHES" \
APP_NAME="$APP_NAME" \
BUNDLE_ID="$BUNDLE_ID" \
APP_IDENTITY="$APP_IDENTITY" \
APP_ENTITLEMENTS="$ROOT/Config/DeveloperID.entitlements" \
"$ROOT/Scripts/package_app.sh" release

APP_BUNDLE="$ROOT/${APP_NAME}.app"
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

# Assemble DMG with /Applications symlink.
DMG_STAGE="${TMP_DIR}/dmg-stage"
mkdir -p "$DMG_STAGE"
cp -R "$APP_BUNDLE" "$DMG_STAGE/${APP_NAME}.app"
ln -s /Applications "$DMG_STAGE/Applications"

rm -f "$DMG_PATH" "$ZIP_PATH"
hdiutil create \
  -volname "${APP_NAME} ${MARKETING_VERSION}" \
  -srcfolder "$DMG_STAGE" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

codesign --force --timestamp --sign "$APP_IDENTITY" "$DMG_PATH"

# Submit DMG to Apple Notarization (notarizes outer DMG and inner .app together).
if [[ -n "${APP_STORE_CONNECT_KEY_PATH:-}" && -f "${APP_STORE_CONNECT_KEY_PATH}" ]]; then
  xcrun notarytool submit "$DMG_PATH" \
    --key "$APP_STORE_CONNECT_KEY_PATH" \
    --key-id "$APP_STORE_CONNECT_KEY_ID" \
    --issuer "$APP_STORE_CONNECT_ISSUER_ID" \
    --wait
elif [[ -n "${APP_STORE_CONNECT_API_KEY_P8:-}" ]]; then
  KEY_TMP="${TMP_DIR}/asc-key.p8"
  printf "%b" "$APP_STORE_CONNECT_API_KEY_P8" > "$KEY_TMP"
  xcrun notarytool submit "$DMG_PATH" \
    --key "$KEY_TMP" \
    --key-id "$APP_STORE_CONNECT_KEY_ID" \
    --issuer "$APP_STORE_CONNECT_ISSUER_ID" \
    --wait
else
  echo "Error: Missing APP_STORE_CONNECT_KEY_PATH or APP_STORE_CONNECT_API_KEY_P8." >&2
  exit 1
fi

# Staple notarization tickets to both .app and .dmg, then create notarized .zip.
xcrun stapler staple "$DMG_PATH"
xcrun stapler validate "$DMG_PATH"

xcrun stapler staple "$APP_BUNDLE"
xcrun stapler validate "$APP_BUNDLE"

/usr/bin/ditto --norsrc -c -k --keepParent "$APP_BUNDLE" "$ZIP_PATH"

spctl --assess --type execute --verbose "$APP_BUNDLE"

echo "Notarized DMG: $DMG_PATH"
echo "Notarized ZIP: $ZIP_PATH"
