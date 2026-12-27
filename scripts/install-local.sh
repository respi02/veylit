#!/bin/zsh -f
# Builds this checkout and installs it over /Applications/Veylit.app, signed with the
# local Apple Development identity so macOS keeps its permissions between builds.
# Back to the official version: brew reinstall --cask veylit
set -e
cd "$(dirname "$0")/.."
[[ "${1:-}" == --no-build ]] || ./scripts/build.sh
APP=build/Veylit.app
ID="$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')"
[[ -n "$ID" ]] || { echo "No Apple Development identity"; exit 1; }
for t in "$APP/Contents/Resources/MediaRemoteAdapter.framework" "$APP/Contents/Resources/MediaRemoteAdapterTestClient" "$APP"; do
  codesign --force --sign "$ID" --timestamp=none "$t"
done
codesign --verify --deep --strict "$APP"

osascript -e 'tell application id "app.veylit.mac" to quit' >/dev/null 2>&1 || true
for i in {1..50}; do pgrep -xq Veylit || break; sleep 0.1; done
pgrep -xq Veylit && { echo "Veylit is still running, quit it first"; exit 1; }
# The official updater would replace this build, so it may only announce updates.
defaults write app.veylit.mac updateAutoDownload -bool false
rm -rf /Applications/Veylit.app
ditto "$APP" /Applications/Veylit.app
open -g /Applications/Veylit.app
echo "Installed $(defaults read /Applications/Veylit.app/Contents/Info CFBundleShortVersionString)"
