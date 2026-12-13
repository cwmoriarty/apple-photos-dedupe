#!/usr/bin/env bash
# Generate a temporary Xcode project via xcodegen, archive ApplePhotosDedupe for macOS
# with automatic cloud signing, and upload directly to TestFlight / App Store Connect.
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
MAS_DISPLAY_NAME=${MAS_DISPLAY_NAME:-PhotosDedupe}
SOURCE_TARGET_DIR=${SOURCE_TARGET_DIR:-ApplePhotosDedupe}
BUNDLE_ID=${BUNDLE_ID:-com.cwmoriarty.apple-photos-dedupe}
TEAM_ID=${TEAM_ID:-H6PKD5RFCR}

for var in APP_STORE_CONNECT_KEY_PATH APP_STORE_CONNECT_KEY_ID APP_STORE_CONNECT_ISSUER_ID; do
  if [[ -z "${!var:-}" ]]; then
    echo "Error: Missing $var (check ${APPLE_KEYS_DIR}/apple-signing.env)." >&2
    exit 1
  fi
done

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "Error: xcodegen is required for TestFlight cloud-signed archive (brew install xcodegen)." >&2
  exit 1
fi

TF_DIR="$ROOT/.build/testflight"
rm -rf "$TF_DIR"
mkdir -p "$TF_DIR"

cat > "$TF_DIR/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>${MAS_DISPLAY_NAME}</string>
    <key>CFBundleDisplayName</key><string>${MAS_DISPLAY_NAME}</string>
    <key>CFBundleIdentifier</key><string>\$(PRODUCT_BUNDLE_IDENTIFIER)</string>
    <key>CFBundleExecutable</key><string>\$(EXECUTABLE_NAME)</string>
    <key>CFBundlePackageType</key><string>\$(PRODUCT_BUNDLE_PACKAGE_TYPE)</string>
    <key>CFBundleShortVersionString</key><string>\$(MARKETING_VERSION)</string>
    <key>CFBundleVersion</key><string>\$(CURRENT_PROJECT_VERSION)</string>
    <key>LSMinimumSystemVersion</key><string>\$(MACOSX_DEPLOYMENT_TARGET)</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.photography</string>
    <key>ITSAppUsesNonExemptEncryption</key><false/>
    <key>NSPhotoLibraryUsageDescription</key><string>${MAS_DISPLAY_NAME} scans your Photos library locally to find duplicate photos and videos and add candidates to the Review Duplicates album.</string>
    <key>NSPhotoLibraryAddUsageDescription</key><string>${MAS_DISPLAY_NAME} creates and updates the Review Duplicates album in Apple Photos.</string>
</dict>
</plist>
PLIST

cat > "$TF_DIR/project.yml" <<YAML
name: ${APP_NAME}
options:
  deploymentTarget:
    macOS: "15.0"
packages:
  ApplePhotosDedupePkg:
    path: ../..
settings:
  base:
    SWIFT_VERSION: "6.0"
    MARKETING_VERSION: "${MARKETING_VERSION}"
    CURRENT_PROJECT_VERSION: "${BUILD_NUMBER}"
    DEVELOPMENT_TEAM: "${TEAM_ID}"
    CODE_SIGN_STYLE: "Automatic"
    CODE_SIGN_IDENTITY: "Apple Development"
    ENABLE_HARDENED_RUNTIME: "YES"
targets:
  ${APP_NAME}:
    type: application
    platform: macOS
    sources:
      - path: ../../Sources/${SOURCE_TARGET_DIR}
      - path: ../../Resources/Assets.xcassets
      - path: ../../Resources/PrivacyInfo.xcprivacy
    dependencies:
      - package: ApplePhotosDedupePkg
        product: DedupeEngine
    settings:
      PRODUCT_NAME: "${APP_NAME}"
      PRODUCT_BUNDLE_IDENTIFIER: "${BUNDLE_ID}"
      INFOPLIST_FILE: "Info.plist"
      CODE_SIGN_ENTITLEMENTS: "../../Config/AppStore.entitlements"
      ASSETCATALOG_COMPILER_APPICON_NAME: "AppIcon"
schemes:
  ${APP_NAME}:
    build:
      targets:
        ${APP_NAME}: all
    archive:
      config: Release
YAML

xcodegen generate --spec "$TF_DIR/project.yml" --project "$TF_DIR"

ARCHIVE_PATH="$TF_DIR/${APP_NAME}.xcarchive"
EXPORT_PATH="$ROOT/dist/testflight"
rm -rf "$EXPORT_PATH"

xcodebuild archive \
  -project "$TF_DIR/${APP_NAME}.xcodeproj" \
  -scheme "${APP_NAME}" \
  -configuration Release \
  -destination "generic/platform=macOS" \
  -archivePath "$ARCHIVE_PATH" \
  -allowProvisioningUpdates

if ! xcodebuild -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportOptionsPlist "$ROOT/Config/ExportOptions.plist" \
  -exportPath "$EXPORT_PATH" \
  -allowProvisioningUpdates; then
  echo "Retrying export with App Store Connect API key..."
  rm -rf "$EXPORT_PATH"
  xcodebuild -exportArchive \
    -archivePath "$ARCHIVE_PATH" \
    -exportOptionsPlist "$ROOT/Config/ExportOptions.plist" \
    -exportPath "$EXPORT_PATH" \
    -allowProvisioningUpdates \
    -authenticationKeyPath "$APP_STORE_CONNECT_KEY_PATH" \
    -authenticationKeyID "$APP_STORE_CONNECT_KEY_ID" \
    -authenticationKeyIssuerID "$APP_STORE_CONNECT_ISSUER_ID"
fi

echo "Uploaded ${APP_NAME} ${MARKETING_VERSION} (${BUILD_NUMBER}) to TestFlight."
