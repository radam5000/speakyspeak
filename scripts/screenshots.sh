#!/bin/bash
# Pictures of the Mac app for the site and the README, from the staged replies only (the demo
# cast in rebuild/Sources/Screen/Demo.swift), never real or private ones (Adam, 25 Aug 2026).
# The app draws its own windows to PNGs and quits: silent, out of sight, no Screen Recording.
#
#   rebuild/Mac/build.sh --no-install && scripts/screenshots.sh [folder] [more switches]
#   e.g. scripts/screenshots.sh ~/Desktop/shots -demoTables     (all switches: Demo.swift)
# The picture is taken 4 seconds in. An empty list or no window means the Mac was too busy for
# that: add -demoPace 5 to wait five times as long.
#
# Until 22 Dec this started the installed app with the old app's demo switch, which the new app
# doesn't know: it would have photographed Adam's own replies. Now it is a copy of the build with
# an id of its own, so it also starts with a new person's settings and window, not Adam's (with
# the real id no window came: macOS remembers that the real one was closed).
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${1:-$(mktemp -d /tmp/ss-shots.XXXXXX)}"; [ $# = 0 ] || shift
APP="$PWD/rebuild/Mac/build/Build/Products/Release/SpeakySpeak.app"; ID=com.adamraabe.SpeakySpeak.demo
[ -d "$APP" ] || { echo "no built app: run rebuild/Mac/build.sh --no-install first"; exit 1; }
mkdir -p "$OUT"; T=$(mktemp -d); trap 'rm -rf "$T"; defaults delete $ID >/dev/null 2>&1 || true' EXIT
ditto "$APP" "$T/SpeakySpeak.app"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $ID" "$T/SpeakySpeak.app/Contents/Info.plist"
codesign -f -s - "$T/SpeakySpeak.app" 2>/dev/null
# without NSTreatUnknownArgumentsAsOpen macOS takes the folder for a file to open
"$T/SpeakySpeak.app/Contents/MacOS/SpeakySpeak" -demo -silent -demoHidden \
  -NSTreatUnknownArgumentsAsOpen NO -demoRoot "$T/library" -demoShot "$OUT" "$@" >/dev/null 2>&1
# the menu bar icon is a window too, one per screen: only the app's own stay
for f in "$OUT"/window-*.png; do
  [ "$(sips -g pixelWidth "$f" | awk '/pixelWidth/{print $2}')" -ge 300 ] || rm -f "$f"
done
ls "$OUT"/window-*.png 2>/dev/null || { echo "no window was drawn in time: add -demoPace 5"; exit 1; }
