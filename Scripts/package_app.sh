#!/usr/bin/env bash
set -euo pipefail

CONF=${1:-release}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

APP_NAME=${APP_NAME:-apple-photos-dedupe}
EXECUTABLE_SOURCE_NAME=${EXECUTABLE_SOURCE_NAME:-ApplePhotosDedupe}
BUNDLE_ID=${BUNDLE_ID:-com.cwmoriarty.apple-photos-dedupe}
MACOS_MIN_VERSION=${MACOS_MIN_VERSION:-15.0}
MENU_BAR_APP=${MENU_BAR_APP:-0}
SIGNING_MODE=${SIGNING_MODE:-}
APP_IDENTITY=${APP_IDENTITY:-}
PROVISIONING_PROFILE=${PROVISIONING_PROFILE:-}

if [[ -f "$ROOT/version.env" ]]; then
  source "$ROOT/version.env"
else
  MARKETING_VERSION=${MARKETING_VERSION:-0.1.0}
  BUILD_NUMBER=${BUILD_NUMBER:-1}
fi

ARCH_LIST=( ${ARCHES:-} )
if [[ ${#ARCH_LIST[@]} -eq 0 ]]; then
  HOST_ARCH=$(uname -m)
  ARCH_LIST=("$HOST_ARCH")
fi

ARCH_FLAGS=()
for ARCH in "${ARCH_LIST[@]}"; do
  ARCH_FLAGS+=(--arch "$ARCH")
done

swift build -c "$CONF" "${ARCH_FLAGS[@]}"
BIN_DIR="$(swift build -c "$CONF" "${ARCH_FLAGS[@]}" --show-bin-path)"

APP="$ROOT/${APP_NAME}.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"

# Compile Asset Catalog (AppIcon -> Assets.car + AppIcon.icns) if present.
ICON_NAME="AppIcon"
ASSETS_CATALOG="$ROOT/Resources/Assets.xcassets"
if [[ -d "$ASSETS_CATALOG" ]] && xcrun -f actool >/dev/null 2>&1; then
  mkdir -p "$ROOT/.build"
  xcrun actool "$ASSETS_CATALOG" \
    --compile "$APP/Contents/Resources" \
    --platform macosx \
    --minimum-deployment-target "$MACOS_MIN_VERSION" \
    --app-icon AppIcon \
    --output-partial-info-plist "$ROOT/.build/actool-partial-info.plist" >/dev/null
  rm -f "$ROOT/.build/actool-partial-info.plist"
fi

# Fallback: Convert Icon.icon to Icon.icns if present.
ICON_SOURCE="$ROOT/Icon.icon"
ICON_TARGET="$ROOT/Icon.icns"
if [[ -f "$ICON_SOURCE" ]]; then
  iconutil --convert icns --output "$ICON_TARGET" "$ICON_SOURCE"
fi
if [[ -f "$ICON_TARGET" && ! -f "$APP/Contents/Resources/AppIcon.icns" ]]; then
  cp "$ICON_TARGET" "$APP/Contents/Resources/Icon.icns"
  ICON_NAME="Icon"
fi

LSUI_VALUE="false"
if [[ "$MENU_BAR_APP" == "1" ]]; then
  LSUI_VALUE="true"
fi

BUILD_TIMESTAMP=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
GIT_COMMIT=$(git rev-parse --short HEAD 2>/dev/null || echo "unknown")

SDK_VER=$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || echo "15.0")
SDK_BUILD=$(xcrun --sdk macosx --show-sdk-build-version 2>/dev/null || echo "24A335")
OS_BUILD=$(sw_vers -buildVersion 2>/dev/null || echo "24A335")
XCODE_PLIST="/Applications/Xcode.app/Contents/Info.plist"
if [[ -f "$XCODE_PLIST" ]]; then
  DTXCODE=$(/usr/libexec/PlistBuddy -c "Print :DTXcode" "$XCODE_PLIST" 2>/dev/null || echo "1600")
  DTXCODE_BUILD=$(/usr/libexec/PlistBuddy -c "Print :DTXcodeBuild" "$XCODE_PLIST" 2>/dev/null || echo "16A242d")
else
  DTXCODE="1600"
  DTXCODE_BUILD="16A242d"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
    <key>CFBundleExecutable</key><string>${APP_NAME}</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${MARKETING_VERSION}</string>
    <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key><string>${MACOS_MIN_VERSION}</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.photography</string>
    <key>LSUIElement</key><${LSUI_VALUE}/>
    <key>CFBundleIconFile</key><string>${ICON_NAME}</string>
    <key>CFBundleIconName</key><string>${ICON_NAME}</string>
    <key>CFBundleSupportedPlatforms</key>
    <array>
        <string>MacOSX</string>
    </array>
    <key>DTPlatformName</key><string>macosx</string>
    <key>DTPlatformVersion</key><string>${SDK_VER}</string>
    <key>DTPlatformBuild</key><string>${SDK_BUILD}</string>
    <key>DTSDKName</key><string>macosx${SDK_VER}</string>
    <key>DTSDKBuild</key><string>${SDK_BUILD}</string>
    <key>DTXcode</key><string>${DTXCODE}</string>
    <key>DTXcodeBuild</key><string>${DTXCODE_BUILD}</string>
    <key>DTCompiler</key><string>com.apple.compilers.llvm.clang.1_0</string>
    <key>BuildMachineOSBuild</key><string>${OS_BUILD}</string>
    <key>ITSAppUsesNonExemptEncryption</key><false/>
    <key>NSPhotoLibraryUsageDescription</key><string>apple-photos-dedupe scans your Photos library locally to find duplicate photos and videos and add candidates to the Review Duplicates album.</string>
    <key>NSPhotoLibraryAddUsageDescription</key><string>apple-photos-dedupe creates and updates the Review Duplicates album in Apple Photos.</string>
    <key>BuildTimestamp</key><string>${BUILD_TIMESTAMP}</string>
    <key>GitCommit</key><string>${GIT_COMMIT}</string>
</dict>
</plist>
PLIST

verify_binary_arches() {
  local binary="$1"; shift
  local expected=("$@")
  local actual
  actual=$(lipo -archs "$binary")
  local actual_count expected_count
  actual_count=$(wc -w <<<"$actual" | tr -d ' ')
  expected_count=${#expected[@]}
  if [[ "$actual_count" -ne "$expected_count" ]]; then
    echo "ERROR: $binary arch mismatch (expected: ${expected[*]}, actual: ${actual})" >&2
    exit 1
  fi
  for arch in "${expected[@]}"; do
    if [[ "$actual" != *"$arch"* ]]; then
      echo "ERROR: $binary missing arch $arch (have: ${actual})" >&2
      exit 1
    fi
  done
}

install_binary() {
  local name="$1"
  local dest="$2"
  local src="${BIN_DIR}/${name}"
  if [[ ! -f "$src" ]]; then
    echo "ERROR: Missing ${name} binary at ${src}" >&2
    exit 1
  fi
  cp "$src" "$dest"
  chmod +x "$dest"
  verify_binary_arches "$dest" "${ARCH_LIST[@]}"
}

install_binary "$EXECUTABLE_SOURCE_NAME" "$APP/Contents/MacOS/$APP_NAME"

# Bundle app resources (if any).
APP_RESOURCES_DIR="$ROOT/Sources/$EXECUTABLE_SOURCE_NAME/Resources"
if [[ -d "$APP_RESOURCES_DIR" ]]; then
  cp -R "$APP_RESOURCES_DIR/." "$APP/Contents/Resources/"
fi

if [[ -f "$ROOT/Resources/PrivacyInfo.xcprivacy" ]]; then
  cp "$ROOT/Resources/PrivacyInfo.xcprivacy" "$APP/Contents/Resources/PrivacyInfo.xcprivacy"
fi

# SwiftPM resource bundles are emitted next to the built binary.
shopt -s nullglob
SWIFTPM_BUNDLES=("${BIN_DIR}/"*.bundle)
shopt -u nullglob
if [[ ${#SWIFTPM_BUNDLES[@]} -gt 0 ]]; then
  for bundle in "${SWIFTPM_BUNDLES[@]}"; do
    cp -R "$bundle" "$APP/Contents/Resources/"
  done
fi

# Embed frameworks if any exist in the build folder.
FRAMEWORK_DIRS=("$BIN_DIR" ".build/$CONF")
for dir in "${FRAMEWORK_DIRS[@]}"; do
  if compgen -G "${dir}/*.framework" >/dev/null; then
    cp -R "${dir}/"*.framework "$APP/Contents/Frameworks/"
    chmod -R a+rX "$APP/Contents/Frameworks"
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/$APP_NAME"
    break
  fi
done

# Remove empty Frameworks directory if unused (App Store validation prefers no empty Frameworks dir).
rmdir "$APP/Contents/Frameworks" 2>/dev/null || true

# Embed provisioning profile when building for Mac App Store / TestFlight.
if [[ -n "$PROVISIONING_PROFILE" ]]; then
  if [[ ! -f "$PROVISIONING_PROFILE" ]]; then
    echo "ERROR: Provisioning profile not found at $PROVISIONING_PROFILE" >&2
    exit 1
  fi
  cp "$PROVISIONING_PROFILE" "$APP/Contents/embedded.provisionprofile"
fi

# Ensure contents are writable before stripping attributes and signing.
chmod -R u+w "$APP"

# Strip extended attributes to prevent AppleDouble files that break code sealing.
xattr -cr "$APP"
find "$APP" -name '._*' -delete

DEFAULT_ENTITLEMENTS="$ROOT/Config/DeveloperID.entitlements"
APP_ENTITLEMENTS=${APP_ENTITLEMENTS:-$DEFAULT_ENTITLEMENTS}

if [[ "$SIGNING_MODE" == "adhoc" || -z "$APP_IDENTITY" ]]; then
  CODESIGN_ARGS=(--force --sign "-")
else
  CODESIGN_ARGS=(--force --timestamp --options runtime --sign "$APP_IDENTITY")
fi

# Sign embedded frameworks and their nested binaries before the app bundle.
sign_frameworks() {
  local fw
  for fw in "$APP/Contents/Frameworks/"*.framework; do
    if [[ ! -d "$fw" ]]; then
      continue
    fi
    while IFS= read -r -d '' bin; do
      codesign "${CODESIGN_ARGS[@]}" "$bin"
    done < <(find "$fw" -type f -perm -111 -print0)
    codesign "${CODESIGN_ARGS[@]}" "$fw"
  done
}
sign_frameworks

codesign "${CODESIGN_ARGS[@]}" \
  --entitlements "$APP_ENTITLEMENTS" \
  "$APP"

echo "Created $APP"
