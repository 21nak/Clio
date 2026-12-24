#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"
CONFIG=debug
NAME="Clio Dev"
BUNDLE_ID=com.clio.app.dev
APP_DIR="$ROOT_DIR/build/Clio Dev.app"

case "${1:-}" in
  ""|--debug) ;;
  --release)
    CONFIG=release
    NAME=Clio
    BUNDLE_ID=com.clio.app
    TEAM="${2:-}"
    PROFILE="${3:-}"
    if [[ $# != 3 || ! "$TEAM" =~ ^[A-Z0-9]{10}$ || -z "$PROFILE" ]]; then
      echo "Usage: $0 --release TEAM_ID NOTARY_PROFILE (submits to Apple)" >&2
      exit 1
    fi
    # Only public identity metadata. Never silently substitute an ad-hoc or development identity.
    identities=$(security find-identity -v -p codesigning)
    identity=$(printf '%s\n' "$identities" | awk -v suffix="($TEAM)\"" '
      /"Developer ID Application: / && $NF == suffix { print $2 }')
    if [[ ! "$identity" =~ ^[A-Fa-f0-9]{40}$ ]]; then
      echo "Expected exactly one valid Developer ID Application identity for the specified team." >&2
      exit 1
    fi
    command -v syspolicy_check >/dev/null
    xcrun --find notarytool >/dev/null
    xcrun --find stapler >/dev/null
    mkdir -p build
    work=$(mktemp -d "$ROOT_DIR/build/.distribution.XXXXXX")
    mounted=false
    cleanup() {
      if [[ "$mounted" == true ]]; then
        hdiutil detach "$work/mount" || exit 1
      fi
      rm -rf "$work"
    }
    trap cleanup EXIT
    APP_DIR="$work/Clio.app"
    ;;
  *) echo "Usage: $0 --debug | --release TEAM_ID NOTARY_PROFILE" >&2; exit 1 ;;
esac

echo "==> Building Clio ($CONFIG)..."
swift build -c "$CONFIG" --product Clio

BIN_PATH="$(swift build -c "$CONFIG" --show-bin-path)/Clio"
if [[ ! -f "$BIN_PATH" ]]; then
  echo "Error: compiled binary not found at $BIN_PATH" >&2
  exit 1
fi

CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "==> Assembling $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/Clio"
chmod +x "$MACOS_DIR/Clio"

if [[ -f "$ROOT_DIR/Assets/AppIcon.icns" ]]; then
  cp "$ROOT_DIR/Assets/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
fi

cat > "$CONTENTS_DIR/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>$NAME</string>
    <key>CFBundleExecutable</key>
    <string>Clio</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.4.1</string>
    <key>CFBundleVersion</key>
    <string>7</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
PLIST

if [[ "$CONFIG" == debug ]]; then
  codesign --force --sign - "$APP_DIR"
  codesign --verify --deep --strict "$APP_DIR"
  echo "Development only: $APP_DIR"
  exit 0
fi

version=$(plutil -extract CFBundleShortVersionString raw "$CONTENTS_DIR/Info.plist")
arch=$(lipo -archs "$MACOS_DIR/Clio")
[[ "$arch" == arm64 || "$arch" == x86_64 ]] || exit 1
output="$ROOT_DIR/build/release-$version"
[[ ! -e "$output" ]] || { echo "Release directory already exists" >&2; exit 1; }
mkdir "$work/assets"
base="$work/assets/Clio-v$version-macos-$arch"
strip -S "$MACOS_DIR/Clio"
codesign --force --sign "$identity" --options runtime --timestamp "$APP_DIR"

# Match Apple's Developer ID Application chain, not a leaf fingerprint that changes on renewal.
requirement="identifier \"$BUNDLE_ID\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$TEAM\""
verify_app() {
  local app="$1" detail
  codesign --verify --deep --strict --all-architectures -R="$requirement" "$app"
  detail=$(LC_ALL=C codesign -dvvv "$app" 2>&1)
  [[ "$detail" == *"TeamIdentifier=$TEAM"* && "$detail" == *"(runtime)"* && "$detail" == *"Timestamp="* ]] || {
    echo 'Wrong signing team, missing Hardened Runtime or secure timestamp' >&2; exit 1;
  }
  [[ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" == "$BUNDLE_ID" ]]
  [[ "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" == "$version" ]]
  [[ "$(lipo -archs "$app/Contents/MacOS/Clio")" == "$arch" ]]
  if LC_ALL=C grep -aEq '/Users/|/private/tmp/|/var/folders/|__DWARF|__debug_info' "$app/Contents/MacOS/Clio"; then
    echo 'Refusing to distribute debug information or local paths' >&2; exit 1
  fi
}

notarize() {
  if ! xcrun notarytool submit "$1" --keychain-profile "$PROFILE" --wait --output-format json > "$work/result.json" ||
     [[ "$(plutil -extract status raw "$work/result.json")" != Accepted ]]; then
    echo "Not accepted by Apple. Review submission $(plutil -extract id raw "$work/result.json" 2>/dev/null || true)" >&2
    exit 1
  fi
}

verify_distribution() {
  verify_app "$1"
  xcrun stapler validate "$1"
  codesign --verify --strict --all-architectures -R="$requirement and notarized" "$1"
  spctl --assess --type execute "$1"
  syspolicy_check distribution "$1"
}

verify_app "$APP_DIR"
# ZIPs cannot be stapled: submit the app first, then archive the stapled app.
ditto -c -k --keepParent "$APP_DIR" "$work/submission.zip"
notarize "$work/submission.zip"
xcrun stapler staple "$APP_DIR"
verify_distribution "$APP_DIR"
ditto -c -k --keepParent "$APP_DIR" "$base.zip"
ditto -x -k "$base.zip" "$work/unpacked"
verify_distribution "$work/unpacked/Clio.app"
diff -qr "$APP_DIR" "$work/unpacked/Clio.app"

mkdir "$work/image"
mv "$APP_DIR" "$work/image/Clio.app"
ln -s /Applications "$work/image/Applications"
hdiutil create -volname "Clio $version" -srcfolder "$work/image" -fs HFS+ -format UDZO "$base.dmg"
codesign --sign "$identity" --timestamp "$base.dmg"
notarize "$base.dmg"
xcrun stapler staple "$base.dmg"
xcrun stapler validate "$base.dmg"
codesign --verify --strict "$base.dmg"
spctl --assess --type open --context context:primary-signature "$base.dmg"
hdiutil verify "$base.dmg"
mkdir "$work/mount"
hdiutil attach -readonly -nobrowse -mountpoint "$work/mount" "$base.dmg"
mounted=true
verify_distribution "$work/mount/Clio.app"
diff -qr "$work/image/Clio.app" "$work/mount/Clio.app"
hdiutil detach "$work/mount"
mounted=false
(cd "$work/assets" && shasum -a 256 *.dmg *.zip > SHA256SUMS.txt && shasum -a 256 -c SHA256SUMS.txt)
mv "$work/assets" "$output"
echo "Verified distribution assets (not published): $output"
