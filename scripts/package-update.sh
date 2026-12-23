#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Build the archive here; never accept a downloaded ZIP as signing input.
./scripts/bundle-app.sh --release
app=build/Clio.app
plist="$app/Contents/Info.plist"
version=$(plutil -extract CFBundleShortVersionString raw "$plist")
arch=$(lipo -archs "$app/Contents/MacOS/Clio")
[[ "$arch" == arm64 || "$arch" == x86_64 ]]
[[ "$(plutil -extract ClioUpdatePublicKey raw "$plist")" == "$(<scripts/update-public-key.txt)" ]]
codesign --verify --strict --deep "$app"
if LC_ALL=C grep -aFq '/Users/' "$app/Contents/MacOS/Clio"; then
  echo 'Local paths remain in signed executable' >&2
  exit 1
fi

archive="build/Clio-v${version}-macos-${arch}.zip"
if [[ -e "$archive" || -e "$archive.sig" ]]; then
  echo "Move the previous ZIP and signature away before packaging: $archive" >&2
  exit 1
fi
swiftc -O scripts/sign-update.swift -o build/clio-sign-update
codesign --force --sign "${CLIO_SIGN_IDENTITY:-Clio Local Dev}" --identifier com.clio.update-signer build/clio-sign-update
ditto -c -k --keepParent "$app" "$archive"
build/clio-sign-update sign "$archive"
shasum -a 256 "$archive" "$archive.sig"
