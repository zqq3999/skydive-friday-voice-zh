#!/bin/sh
# Builds build/Friday.app from Friday.swift with the system Swift compiler.
#   friday/build.sh            build only
#   friday/build.sh --install  build, then copy to ~/Applications/Friday.app
#                                (first installation only). The installed copy is the
#                                one to grant Accessibility.
# Signed with your Apple Development identity when available (stable across rebuilds).
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
VOICE="$(cd "$HERE/.." && pwd)/bin/friday-voice"
mkdir -p "$HERE/build"
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/friday-build.XXXXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/Friday.app"
mkdir -p "$APP/Contents/MacOS"
swiftc -module-cache-path "$HERE/build/cache" -O -swift-version 5 -target arm64-apple-macos14.2 \
  "$HERE/Friday.swift" -o "$APP/Contents/MacOS/Friday"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.skydive-friday-voice.friday</string>
  <key>CFBundleName</key><string>Friday</string>
  <key>CFBundleExecutable</key><string>Friday</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0.0</string>
  <key>FridayVoiceCommand</key><string>$VOICE</string>
  <key>LSMinimumSystemVersion</key><string>14.2</string>
  <key>NSMicrophoneUsageDescription</key><string>本机识别 Sky Dive 和语音活动，可从 Friday 菜单暂停。</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>仅允许本地离线识别唤醒词和静音指令。</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
xattr -cr "$APP"
# Sign with a stable identity so macOS keeps the Accessibility grant across rebuilds:
# $FRIDAY_SIGN_ID if set, else the first "Apple Development" identity, else ad-hoc.
SIGN_ID="${FRIDAY_SIGN_ID:-$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*) \([0-9A-F]\{40\}\) "Apple Development:.*/\1/p' | head -1)}"
if [ -n "$SIGN_ID" ]; then
  codesign --force --sign "$SIGN_ID" "$APP" >/dev/null
  echo "signed with identity $SIGN_ID"
else
  codesign --force --sign - "$APP" >/dev/null
  echo "signed ad-hoc (Accessibility may need re-approval after each rebuild)"
fi
"$APP/Contents/MacOS/Friday" --test-wake
codesign --verify --strict "$APP"
OUT="$HERE/build/Friday.app"
if [ -e "$OUT" ]; then mv "$OUT" "$HERE/build/Friday-$(date +%s).app"; fi
ditto --noextattr "$APP" "$OUT"
echo "$OUT"

if [ "${1:-}" = "--install" ]; then
  DEST="$HOME/Applications/Friday.app"
  if [ -e "$DEST" ]; then echo "Move the existing Friday.app aside first."; exit 1; fi
  mkdir -p "$HOME/Applications"
  ditto --noextattr "$APP" "$DEST"
  echo "installed: $DEST"
fi
