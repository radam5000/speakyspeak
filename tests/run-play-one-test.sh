#!/bin/bash
# Play One or Play All (12/7, Adam's idea board: "Play / All" at the left of
# the bar, "Speed / 1.25" at its right, the volume button gone). Launches a
# COPY of the built app (its own bundle id, its own queue, volume 0) in Look:
# List with three short replies, twice:
#
#   One:  play starts the first reply; when it ends nothing else starts, the
#         deck holds; play then plays the next one, and only that one
#   All:  play starts the first reply and the others follow by themselves
#   Repeat one (12/10): the first reply plays again and again, nothing else
#   Repeat all (12/10): the three play, then the first again, and on
#   Play only new (12/10): play plays one old reply and nothing old follows;
#         a reply that lands at 8 s plays by itself
#
#   tests/run-play-one-test.sh [path/to/SpeakySpeak.app]
set -u
cd "$(dirname "$0")/.."
APP=${1:-SpeakySpeak.app}
ID=com.adamraabe.SpeakySpeak.playonetest
TMP=$(mktemp -d)
cleanup() { [ -n "${PID:-}" ] && kill "$PID" 2>/dev/null; defaults delete "$ID" >/dev/null 2>&1; rm -rf "$TMP"; }
trap cleanup EXIT
[ -x "$APP/Contents/MacOS/SpeakySpeak" ] || { echo "FAIL: no built app at $APP"; exit 1; }
cp -R "$APP" "$TMP/Test.app"
/usr/libexec/PlistBuddy -c "Set CFBundleIdentifier $ID" "$TMP/Test.app/Contents/Info.plist"
codesign --force --deep -s - "$TMP/Test.app" >/dev/null 2>&1
ffmpeg -loglevel error -f lavfi -i anullsrc=r=24000:cl=mono -t 2 -c:a aac "$TMP/s.m4a" || exit 1

# one run: $1 = one | all, $2 more events; prints the deck's log
run() {
  local R="$TMP/root-$1"; mkdir -p "$R/queue"
  /usr/bin/python3 - "$R/queue" "$TMP/s.m4a" <<'PY'
import json, sys, time, shutil
q, audio = sys.argv[1], sys.argv[2]
now = int(time.time()) - 600
for k, sid in enumerate(["aaaa1111", "bbbb2222", "cccc3333"]):
    id_ = f"{now + k * 60}-{sid}"
    json.dump({"session": sid, "project": "demo", "title": f"demo {sid[:4]}", "preview": "a short reply",
               "text": "a short reply", "created": now + k * 60}, open(f"{q}/{id_}.json", "w"))
    shutil.copy(audio, f"{q}/{id_}.m4a")
PY
  defaults delete "$ID" >/dev/null 2>&1
  defaults write "$ID" deckLook list
  defaults write "$ID" volume -float 0
  # the bar's Play One or All set by hand at 1.5 s, play at 2.5 s; in One, the play button at 9 s
  SPEAKYSPEAK_TAPE_EVENTS="open@1;$1@1.5;play@2.5${2:-}" SPEAKYSPEAK_TEST_MIC=/nonexistent/mic \
    SPEAKYSPEAK_SPEECH_ROOT="$R" "$TMP/Test.app/Contents/MacOS/SpeakySpeak" >/dev/null 2>&1 &
  PID=$!
  if [ "$1" = newonly ]; then
    sleep 8
    /usr/bin/python3 - "$R/queue" "$TMP/s.m4a" <<'PY'
import json, sys, time, shutil, os
q, audio = sys.argv[1], sys.argv[2]
now = int(time.time()); id_ = f"{now}-dddd4444"
shutil.copy(audio, f"{q}/{id_}.m4a")
json.dump({"session": "dddd4444", "project": "demo", "title": "demo dddd", "preview": "a new reply",
           "text": "a new reply", "created": now}, open(f"{q}/{id_}.json.tmp", "w"))
os.rename(f"{q}/{id_}.json.tmp", f"{q}/{id_}.json")
PY
    sleep 7
  else
    sleep 15
  fi
  kill "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; PID=
  cat "$R/deck.log"
}

run one ";toggle@9" > "$TMP/one.log"
run all > "$TMP/all.log"
run repeatone > "$TMP/r1.log"
run repeatall > "$TMP/ra.log"
run newonly > "$TMP/no.log"
/usr/bin/python3 - "$TMP/one.log" "$TMP/all.log" "$TMP/r1.log" "$TMP/ra.log" "$TMP/no.log" <<'PY'
import re, sys
nw = open(sys.argv[5]).read().splitlines()
one, all_ = open(sys.argv[1]).read().splitlines(), open(sys.argv[2]).read().splitlines()
r1, ra = open(sys.argv[3]).read().splitlines(), open(sys.argv[4]).read().splitlines()
fails = 0
def check(ok, what):
    global fails
    print(("  ok    " if ok else "  FAIL  ") + what)
    if not ok: fails += 1
def t(l): return int(l[11:13]) * 3600 + int(l[14:16]) * 60 + float(l[17:19])
def plays(lines): return [l for l in lines if re.search(r" playing \d", l)]
for name, lines in (("One", one), ("All", all_), ("Repeat one", r1), ("Repeat all", ra), ("Only new", nw)):
    for l in lines:
        if re.search(r" (playing|finished) \d|play one|play all|played one|paused|waiting", l): print("   ", name, l[11:19], l[26:])
check(any("play one: stops after each reply" in l for l in one), "One: the bar's Play One is set")
p1 = plays(one)
held = [l for l in one if "played one: new replies wait for play" in l]
check(held, "One: the first reply ends and the deck holds")
# the play button at 9 s: the next reply, and no third by itself
check(len(p1) == 2, f"One: play plays the next reply, and only that one ({len(p1)} started)")
if len(p1) == 2:
    check(t(p1[1]) - t(p1[0]) >= 5, "One: the second waited for the play button, not the end of the first")
p2 = plays(all_)
check(len(p2) == 3, f"All: the three replies play one after another ({len(p2)} started)")
check(not any("played one" in l for l in all_), "All: nothing holds after a reply")
def ids(lines): return [re.search(r" playing (\S+)", l).group(1) for l in plays(lines)]
i1 = ids(r1)
check(any("repeat one: plays the same reply again" in l for l in r1), "Repeat one: set")
check(len(i1) >= 3 and len(set(i1)) == 1, f"Repeat one: the same reply again and again ({len(i1)} starts, {len(set(i1))} replies)")
ia = ids(ra)
check(any("repeat all: plays on" in l for l in ra), "Repeat all: set")
check(len(ia) >= 4 and len(set(ia[:3])) == 3 and ia[3] == ia[0], f"Repeat all: the three, then the first again ({ia})")
inw = ids(nw)
check(any("play only new" in l for l in nw), "Only new: set")
check(len(inw) == 2 and "dddd4444" not in inw[0] and "dddd4444" in inw[1],
      f"Only new: play plays one old reply, nothing old follows, the new one plays as it lands ({inw})")
print("FAIL" if fails else "PASS")
sys.exit(1 if fails else 0)
PY
