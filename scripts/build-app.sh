#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="SkyHog"
BUNDLE_ID="com.skyhog.agent"
VERSION="1.0.0"
DIST_DIR="$ROOT_DIR/dist"
APP_DIR="$DIST_DIR/$APP_NAME.app"
ICONSET_DIR="$DIST_DIR/AppIcon.iconset"

cd "$ROOT_DIR"

echo "▸ Building $APP_NAME (Release, arm64)..."
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/skyhog-clang-cache}"
export TMPDIR="${TMPDIR:-/tmp}"
mkdir -p "$CLANG_MODULE_CACHE_PATH" /tmp/skyhog-spm-cache

swift build -c release --product "$APP_NAME" --build-system native --disable-index-store --cache-path /tmp/skyhog-spm-cache --disable-sandbox

BIN_PATH="$(swift build -c release --product "$APP_NAME" --build-system native --disable-index-store --cache-path /tmp/skyhog-spm-cache --disable-sandbox --show-bin-path)/$APP_NAME"
if [[ ! -f "$BIN_PATH" ]]; then
  echo "Error: Binary not found at $BIN_PATH" >&2
  exit 1
fi

echo "▸ Creating app bundle at $APP_DIR..."
rm -rf "$APP_DIR" "$ICONSET_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/$APP_NAME"
chmod +x "$APP_DIR/Contents/MacOS/$APP_NAME"

# Copy SwiftPM resource bundles (e.g. WhisperKit / swift-transformers resources if emitted)
BIN_DIR="$(dirname "$BIN_PATH")"
for bundle in "$BIN_DIR"/*.bundle; do
  if [[ -d "$bundle" ]]; then
    cp -R "$bundle" "$APP_DIR/Contents/Resources/"
  fi
done

echo "▸ Generating Apple-style AppIcon.icns..."
swift "$ROOT_DIR/scripts/generate-icon.swift" "$ICONSET_DIR"
iconutil -c icns "$ICONSET_DIR" -o "$APP_DIR/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET_DIR"

echo "▸ Writing Info.plist..."
cat > "$APP_DIR/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>ru</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>SkyHog использует микрофон для локального распознавания голосовых команд на Apple Neural Engine.</string>
    <key>NSBluetoothAlwaysUsageDescription</key>
    <string>SkyHog использует Bluetooth для запуска по кнопке ИИ-ассистента на наушниках Nothing Headphone (1).</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>SkyHog использует распознавание речи для преобразования голосовых команд в текст.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>SkyHog использует ScreenCaptureKit для анализа экрана и точного управления интерфейсом macOS.</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>SkyHog использует AppleScript для быстрого управления приложениями macOS без лишних кликов.</string>
</dict>
</plist>
EOF

CERT_NAME="SkyHog Local Signing"
if security find-identity -v -p codesigning 2>/dev/null | grep -q "$CERT_NAME"; then
  echo "▸ Signing $APP_DIR with persistent certificate ('$CERT_NAME') and stable Designated Requirement..."
  codesign --force --deep \
    --sign "$CERT_NAME" \
    --identifier "$BUNDLE_ID" \
    --requirements "=designated => identifier \"$BUNDLE_ID\" and certificate leaf[subject.CN] = \"$CERT_NAME\"" \
    "$APP_DIR"
else
  echo "▸ WARNING: Persistent cert '$CERT_NAME' not found — falling back to ad-hoc signing."
  echo "  Run ./scripts/setup-signing.sh once so macOS NEVER resets permissions on rebuild!"
  codesign --force --deep --sign - --identifier "$BUNDLE_ID" "$APP_DIR"
fi

echo "▸ Designated Requirement:"
codesign -d -r- "$APP_DIR" 2>&1 | grep -E "designated|Identifier" || true

if [[ "${1:-}" == "--install" ]]; then
  echo "▸ Installing to /Applications/$APP_NAME.app..."
  killall "$APP_NAME" 2>/dev/null || true
  rm -rf "/Applications/$APP_NAME.app"
  cp -R "$APP_DIR" "/Applications/$APP_NAME.app"
  echo "✓ Installed! Launching /Applications/$APP_NAME.app..."
  open "/Applications/$APP_NAME.app"
else
  echo "✓ Done! Bundle ready at: $APP_DIR"
  echo "  Run with: open \"$APP_DIR\"  (or ./scripts/build-app.sh --install)"
fi
