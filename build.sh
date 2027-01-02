#!/bin/sh
# Builds dist/Zi.app. `./build.sh --install` also puts it in /Applications and starts it.
set -eu
cd "$(dirname "$0")"
PATH="$HOME/.blood/bin:$PATH"

if [ ! -f vendor/lib/libtinyasr.a ]; then
  mkdir -p vendor/lib
  cargo build --release --features c-api --manifest-path vendor/tinyasr/Cargo.toml
  cp vendor/tinyasr/target/release/libtinyasr.a vendor/lib/
fi

blood test
app=dist/Zi.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
blood build zi.main -o "$app/Contents/MacOS/zi"
cp Info.plist "$app/Contents/"
cp models/ro-sq.tzf models/silero_vad.onnx assets/Zi.icns "$app/Contents/Resources/"
cp assets/allow.png assets/allow-27.png "$app/Contents/Resources/"
cp vendor/tinyasr/LICENSE "$app/Contents/Resources/LICENSE-tinyasr"
cp models/LICENSE-silero-vad "$app/Contents/Resources/"

if [ -n "${ZI_SIGN:-}" ]; then
  # For other people's Macs: notarization wants the hardened runtime and a timestamp.
  codesign --force --options runtime --timestamp --entitlements Zi.entitlements --sign "$ZI_SIGN" "$app"
else
  # A real identity keeps the Accessibility permission across rebuilds; ad-hoc signing loses it.
  id=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
  codesign --force --sign "${id:--}" "$app"
fi

if [ "${1:-}" = --install ]; then
  pkill -f /Applications/Zi.app/Contents/MacOS/zi && sleep 1 || true
  rm -rf /Applications/Zi.app
  cp -R "$app" /Applications/
  open /Applications/Zi.app
fi
