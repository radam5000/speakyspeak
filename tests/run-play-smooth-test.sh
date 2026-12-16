#!/bin/bash
# The deck stays responsive while a reply plays (12/7, Adam: "so painfully
# slow now"). Launches a COPY of the built app (its own bundle id, its own
# queue, volume 0) in Look: List with the REAL microphone watcher (no
# SPEAKYSPEAK_TEST_MIC), plays a silent reply for about 20 s, and reads the
# app's own main-thread numbers (SPEAKYSPEAK_TAPE_PERF=1: how late a 1/120 s
# timer comes, every 2 s). Build 633 read Core Audio on the main thread four
# times a second while playing: 8 stalls of 125-140 ms every 2 s on the Pro.
#
#   tests/run-play-smooth-test.sh [path/to/SpeakySpeak.app]
set -u
cd "$(dirname "$0")/.."
APP=${1:-SpeakySpeak.app}
ID=com.adamraabe.SpeakySpeak.playsmooth
TMP=$(mktemp -d)
cleanup() { [ -n "${PID:-}" ] && kill "$PID" 2>/dev/null; defaults delete "$ID" >/dev/null 2>&1; rm -rf "$TMP"; }
trap cleanup EXIT
[ -x "$APP/Contents/MacOS/SpeakySpeak" ] || { echo "FAIL: no built app at $APP"; exit 1; }
cp -R "$APP" "$TMP/Test.app"
/usr/libexec/PlistBuddy -c "Set CFBundleIdentifier $ID" "$TMP/Test.app/Contents/Info.plist"
codesign --force --deep -s - "$TMP/Test.app" >/dev/null 2>&1
R="$TMP/root"; mkdir -p "$R/queue"
ffmpeg -loglevel error -f lavfi -i anullsrc=r=24000:cl=mono -t 40 -c:a aac "$TMP/s.m4a" || exit 1
NOW=$(date +%s); ID1="$((NOW-5))-aaaa1111"
cp "$TMP/s.m4a" "$R/queue/$ID1.m4a"
printf '{"session":"aaaa1111","project":"demo","title":"demo","preview":"p","text":"t","created":%s}' $((NOW-5)) > "$R/queue/$ID1.json"
defaults write "$ID" deckLook list
defaults write "$ID" volume -float 0
SPEAKYSPEAK_TAPE_PERF=1 SPEAKYSPEAK_TAPE_EVENTS="open@1;play@3" SPEAKYSPEAK_SPEECH_ROOT="$R" \
  "$TMP/Test.app/Contents/MacOS/SpeakySpeak" >/dev/null 2>&1 &
PID=$!
sleep 28
kill "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; PID=
# the first 6 s after play settle the window and the first scans; then 16 s
/usr/bin/python3 - "$R/deck.log" <<'PY'
import re, sys
lines = open(sys.argv[1]).read().splitlines()
start = next((i for i, l in enumerate(lines) if re.search(r" playing \d", l)), None)
if start is None:
    print("  FAIL  the reply never played"); print("FAIL"); sys.exit(1)
perf = [l for l in lines[start:] if "tape perf" in l][3:11]
over = sum(int(re.search(r"over 50 ms (\d+)", l).group(1)) for l in perf)
worst = max(float(re.search(r"max ([\d.]+) ms", l).group(1)) for l in perf) if perf else 0
for l in perf: print("   ", l[11:19], l[26:])
ok = len(perf) >= 6 and over <= 2
print(("  ok    " if ok else "  FAIL  ") + f"while it plays the main thread keeps up: {over} turns over 50 ms in {2*len(perf)} s (worst {worst:.0f} ms)")
print("PASS" if ok else "FAIL")
sys.exit(0 if ok else 1)
PY
