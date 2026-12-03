#!/usr/bin/env bash
# Build universal (arm64 + x86_64) ApplePhotosDedupe.app signed for Mac App Store,
# package into a signed .pkg installer, validate, and upload to TestFlight via altool.
set -euo pipefail

MODE=${1:-upload} # "validate" or "upload"
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

source "$ROOT/version.env"

APPLE_KEYS_DIR="${APPLE_KEYS_DIR:-$HOME/Documents/dev/AppleKeys}"
if [[ -f "${APPLE_KEYS_DIR}/apple-signing.env" ]]; then
  # shellcheck source=/dev/null
  source "${APPLE_KEYS_DIR}/apple-signing.env"
fi

APP_NAME=${APP_NAME:-ApplePhotosDedupe}
BUNDLE_ID=${BUNDLE_ID:-com.cwmoriarty.apple-photos-dedupe}
ARCHES=${ARCHES:-"arm64 x86_64"}
DIST_DIR="$ROOT/dist"
mkdir -p "$DIST_DIR"

PKG_PATH="$DIST_DIR/${APP_NAME}-${MARKETING_VERSION}-build${BUILD_NUMBER}.pkg"
MAS_PROFILE="${MAS_PROVISIONING_PROFILE:-$APPLE_KEYS_DIR/ApplePhotosDedupe_Mac_App_Store.provisionprofile}"

for f in "${MAS_APP_PRIVATE_KEY:-}" "${MAS_APP_CERT:-}" "${MAS_INSTALLER_PRIVATE_KEY:-}" "${MAS_INSTALLER_CERT:-}" "${MAS_PROFILE}" "${APP_STORE_CONNECT_KEY_PATH:-}"; do
  if [[ -z "$f" || ! -f "$f" ]]; then
    echo "Error: Missing Mac App Store signing file: ${f:-<unset>}" >&2
    exit 1
  fi
done

TMP_DIR="$(mktemp -d)"
KC="${TMP_DIR}/mas-signing.keychain-db"
KPW="$(openssl rand -hex 16)"
ORIG_KCS=$(security list-keychains -d user | tr -d '"')

cleanup() {
  # shellcheck disable=SC2086
  security list-keychains -d user -s ${ORIG_KCS} >/dev/null 2>&1 || true
  security delete-keychain "${KC}" >/dev/null 2>&1 || true
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

security create-keychain -p "${KPW}" "${KC}"
security set-keychain-settings -lut 3600 "${KC}"
security unlock-keychain -p "${KPW}" "${KC}"
if [[ -n "${WWDR_INTERMEDIATE:-}" && -f "${WWDR_INTERMEDIATE}" ]]; then
  security import "${WWDR_INTERMEDIATE}" -k "${KC}" -T /usr/bin/codesign -T /usr/bin/productbuild >/dev/null
fi
security import "${MAS_APP_CERT}" -k "${KC}" -T /usr/bin/codesign >/dev/null
security import "${MAS_APP_PRIVATE_KEY}" -k "${KC}" -T /usr/bin/codesign >/dev/null
security import "${MAS_INSTALLER_CERT}" -k "${KC}" -T /usr/bin/productbuild -T /usr/bin/productsign >/dev/null
security import "${MAS_INSTALLER_PRIVATE_KEY}" -k "${KC}" -T /usr/bin/productbuild -T /usr/bin/productsign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign:,productbuild:,productsign: -s -k "${KPW}" "${KC}" >/dev/null
# shellcheck disable=SC2086
security list-keychains -d user -s "${KC}" ${ORIG_KCS}

ARCHES="$ARCHES" \
APP_NAME="$APP_NAME" \
BUNDLE_ID="$BUNDLE_ID" \
APP_IDENTITY="$MAS_APP_IDENTITY" \
PROVISIONING_PROFILE="$MAS_PROFILE" \
APP_ENTITLEMENTS="$ROOT/Config/AppStore.entitlements" \
"$ROOT/Scripts/package_app.sh" release

APP_BUNDLE="$ROOT/${APP_NAME}.app"
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

rm -f "$PKG_PATH"
productbuild \
  --component "$APP_BUNDLE" /Applications \
  --sign "$MAS_INSTALLER_IDENTITY" \
  --keychain "$KC" \
  "$PKG_PATH"

pkgutil --check-signature "$PKG_PATH"

if [[ "$MODE" == "validate" ]]; then
  xcrun altool --validate-app "$PKG_PATH" \
    --api-key "$APP_STORE_CONNECT_KEY_ID" \
    --api-issuer "$APP_STORE_CONNECT_ISSUER_ID" \
    --p8-file-path "$APP_STORE_CONNECT_KEY_PATH"
else
  xcrun altool --upload-package "$PKG_PATH" \
    --api-key "$APP_STORE_CONNECT_KEY_ID" \
    --api-issuer "$APP_STORE_CONNECT_ISSUER_ID" \
    --p8-file-path "$APP_STORE_CONNECT_KEY_PATH"
fi

echo "Done ($MODE): $PKG_PATH"
