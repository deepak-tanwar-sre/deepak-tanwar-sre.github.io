#!/usr/bin/env bash
# Builds the Mac app and installs it to /Applications:  ./install-mac.sh
# (Pressing ▶︎ in Xcode only runs a temporary copy from Xcode's build folder.)
set -euo pipefail
cd "$(dirname "$0")"

[ -f Signing.xcconfig ] && [ -d Dictate.xcodeproj ] || { echo "First run: ./setup.sh"; exit 1; }

BUILD="$PWD/build/mac"
LOG="$BUILD/build.log"
mkdir -p "$BUILD"
echo "🔨 Building Dictate for Mac (1–3 minutes)…"

build() {
  xcodebuild -project Dictate.xcodeproj -scheme 'Dictate Mac' -configuration Release \
    -destination 'platform=macOS' -derivedDataPath "$BUILD" "$@" build >"$LOG" 2>&1
}

if build -allowProvisioningUpdates; then
  echo "✅ Built and signed with your Apple team"
else
  echo "⚠️  Signing with your team failed; building with a local signature instead."
  echo "   (Works fine; macOS may ask for Accessibility again after each reinstall.)"
  build CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER= || {
    echo "❌ Build failed. Last lines of $LOG:"; tail -25 "$LOG"; exit 1; }
fi

APP="$BUILD/Build/Products/Release/Dictate.app"
[ -d "$APP" ] || { echo "❌ Built app not found at $APP"; exit 1; }

# Quit the running Mac Dictate (only the one whose bundle id we build).
BUNDLE_ID="$(cat .bundle_prefix).mac"
osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
sleep 1

rm -rf /Applications/Dictate.app
cp -R "$APP" /Applications/Dictate.app
echo "✅ Installed /Applications/Dictate.app"
open /Applications/Dictate.app
echo
echo "Next: in the Dictate window, allow Microphone + Accessibility, paste your Groq key,"
echo "click Test connection, and turn on 'Open at login'. Then hold Right ⌥ Option in any app."
