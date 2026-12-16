#!/bin/bash
# How the list's read-along page follows the voice (12/6, Adam's video of
# build 631: "weird and slow and jerky and it keeps moving to the wrong
# spots"). Launches a COPY of the built app (its own bundle id, its own
# queue, volume 0) in Look: List, with replies that have real markdown and
# word timings on silent audio, opens the full deck one column wide, slides
# the read-along page out and lets it play through several replies. The app's
# FollowProbe logs every move of the page (a short window, 520 x 420, so passages run low) and every change of the reply it
# holds; this script checks them:
#
#   no flip back:  when a reply ends, the page goes on to the next and never
#                  back to the one just finished
#   smooth:        each glide moves a little every frame: no single frame
#                  carries a big share of it, no stall inside it
#   one way:       a glide never turns back on itself
#   top, then 3/4: a reply that starts is set at the page's top; a passage that
#                  runs below three quarters comes back to a third of the way
#                  down (12/7, Adam's iPad screenshots)
#   no wait:       the next reply starts within 1.5 s of the last one ending,
#                  even when the other Mac does not answer
#   kept still:    a reply landing above the one playing (12 s in) does not push
#                  it down the page (12/7, Adam's iPad: "they shouldn't cause
#                  anything to jerkily move")
#
#   tests/run-follow-test.sh [path/to/SpeakySpeak.app]
#   FOLLOW_LOG=/path keeps the copy's deck.log; FOLLOW_SAMPLE=/path profiles it while it plays;
#   FOLLOW_VIDEO=/path.mov records the window
set -u
cd "$(dirname "$0")/.."
APP=${1:-SpeakySpeak.app}
ID=com.adamraabe.SpeakySpeak.followtest
TMP=$(mktemp -d)
cleanup() { [ -n "${PID:-}" ] && kill "$PID" 2>/dev/null; defaults delete "$ID" >/dev/null 2>&1; rm -rf "$TMP"; }
trap cleanup EXIT
[ -x "$APP/Contents/MacOS/SpeakySpeak" ] || { echo "FAIL: no built app at $APP"; exit 1; }
cp -R "$APP" "$TMP/Test.app"
/usr/libexec/PlistBuddy -c "Set CFBundleIdentifier $ID" "$TMP/Test.app/Contents/Info.plist"
codesign --force --deep -s - "$TMP/Test.app" >/dev/null 2>&1
R="$TMP/root"; mkdir -p "$R/queue"
ffmpeg -loglevel error -f lavfi -i anullsrc=r=24000:cl=mono -t 14 -c:a aac "$TMP/s.m4a" || exit 1
mkdir -p "$TMP/late"
/usr/bin/python3 - "$R/queue" "$TMP/s.m4a" "$TMP/late" <<'PY'
import json, sys, time, shutil, random
q, audio, late = sys.argv[1], sys.argv[2], sys.argv[3]
random.seed(11)
vocab = ("the page follows the voice through every reply and the lit sentence should sit at one "
         "steady height while the words glide up smoothly so reading along feels calm and natural").split()
def sent(n): return " ".join(random.choice(vocab) for _ in range(n)).capitalize() + "."
now = int(time.time()) - 2000
for k in range(6):
    sid = ["aaaa1111", "bbbb2222", "cccc3333"][k % 3]
    # six passages, about 13 s spoken: enough to run below three quarters of a short page
    md = "\n\n".join([sent(7) + " " + sent(6),
                      "- **First:** " + sent(5) + "\n- **Then:** " + sent(5) + "\n- **Last:** " + sent(5),
                      sent(8), sent(7), sent(6)])
    spoken = md.replace("**", "").replace("- ", "").split()
    words, t = [], 0.0
    for w in spoken:
        words.append({"w": w, "s": round(t, 3), "e": round(t + 0.2, 3)}); t += 0.25
    id_ = f"{now + k * 60}-{sid}"
    json.dump({"session": sid, "project": "demo", "title": f"demo {sid[:4]}", "preview": " ".join(spoken[:12]),
               "text": " ".join(spoken), "md": md, "words": words, "created": now + k * 60}, open(f"{q}/{id_}.json", "w"))
    shutil.copy(audio, f"{q}/{id_}.m4a")
# one more, written 12 s into the run: the newest, so it lands above the one playing
# (heard already, so the play order stays as it was)
md = "\n\n".join([sent(9) + " " + sent(8), sent(9), sent(8) + " " + sent(7), sent(9)])
spoken = md.split()
words = [{"w": w, "s": round(i * 0.25, 3), "e": round(i * 0.25 + 0.2, 3)} for i, w in enumerate(spoken)]
created = int(time.time()) + 12
id_ = f"{created}-dddd4444"
json.dump({"session": "dddd4444", "project": "demo", "title": "demo late", "preview": " ".join(spoken[:12]),
           "text": " ".join(spoken), "md": md, "words": words, "created": created}, open(f"{late}/{id_}.json", "w"))
shutil.copy(audio, f"{late}/{id_}.m4a")
open(f"{late}/{id_}.done", "w").close()
PY
defaults write "$ID" deckLook list
defaults write "$ID" volume -float 0
EV="open@1;size ${FOLLOW_SIZE:-520 420}@1.6;play@4;read@6;back@25"
SPEAKYSPEAK_FOLLOW_PROBE=1 SPEAKYSPEAK_TAPE_EVENTS="$EV" SPEAKYSPEAK_TEST_MIC=/nonexistent/mic \
  SPEAKYSPEAK_SPEECH_ROOT="$R" "$TMP/Test.app/Contents/MacOS/SpeakySpeak" >/dev/null 2>&1 &
PID=$!
if [ -n "${FOLLOW_VIDEO:-}" ]; then
  # a recording of the window from 4 s on, to look at frame by frame (skill ui-review)
  for _ in $(seq 1 40); do grep -q "window at" "$R/deck.log" 2>/dev/null && break; sleep 0.1; done
  RECT=$(grep -o "window at [0-9,-]*" "$R/deck.log" | tail -1 | cut -d' ' -f3)
  screencapture -v -V $(( ${FOLLOW_SECONDS:-40} - 6 )) -R "$RECT" "$FOLLOW_VIDEO" >/dev/null 2>&1 &
fi
if [ -n "${FOLLOW_SAMPLE:-}" ]; then
  # a profile of the app while it plays and follows (from 8 s, for 10 s)
  sleep 8; sample "$PID" 10 -file "$FOLLOW_SAMPLE" >/dev/null 2>&1; sleep $(( ${FOLLOW_SECONDS:-40} - 18 ))
else
  sleep 12
  mv "$TMP"/late/*.done "$TMP"/late/*.m4a "$R/queue/" && mv "$TMP"/late/*.json "$R/queue/"
  sleep $(( ${FOLLOW_SECONDS:-50} - 12 ))
fi
kill "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; PID=
[ -n "${FOLLOW_LOG:-}" ] && cp "$R/deck.log" "$FOLLOW_LOG"
/usr/bin/python3 - "$R/deck.log" <<'PY'
import re, sys
from datetime import datetime
lines = open(sys.argv[1]).read().splitlines()
fails = 0
def check(ok, what):
    global fails
    print(("  ok    " if ok else "  FAIL  ") + what)
    if not ok: fails += 1
def t(l): return datetime.strptime(l[:19], "%Y-%m-%d %H:%M:%S")
for l in lines:
    if "follow probe" in l or re.search(r" (playing|finished) \d", l) or "peer check" in l:
        print("   ", l[11:19], l[26:])
flips = [l for l in lines if "(flip back)" in l]
check(not flips, f"the page never flips back to the reply just finished ({len(flips)} flips)")
moves = [re.search(r"move (-?\d+) pt in ([\d.]+) s, (\d+) frames \((\d+) a second\), biggest step (\d+) pt, turns (\d+), stalls ([\d.]+) s", l) for l in lines]
moves = [m for m in moves if m]
check(len(moves) >= 3, f"the page moved with the voice ({len(moves)} moves)")
# a jump is one frame carrying a big share of the move (build 631: 50 of 120 pt,
# 92 of 191); a stall is the page standing still inside a glide. The frame rate
# itself is the machine's: under load the display link gets about 45 of 60.
# (a stall up to 0.4 s is the Pro under load, load average 10 and up: seen 12/7
# as a single 0.27 s wait on the window server; build 631's were the glides themselves)
rough = [m.group(0) for m in moves if int(m.group(5)) > max(15, 0.2 * abs(int(m.group(1)))) or float(m.group(7)) > 0.4]
check(not rough, f"every glide is smooth: no jump, no stall ({len(rough)} rough)" + "".join("\n          " + r for r in rough))
# (a settle of a few points as a page opens and lays itself out is not a glide)
turned = [m.group(0) for m in moves if int(m.group(6)) > 0 and abs(int(m.group(1))) >= 20]
check(not turned, f"no glide turns back on itself ({len(turned)})" + "".join("\n          " + r for r in turned))
text = "\n".join(lines)
heads = [float(x) for x in re.findall(r"follow probe: head at ([\d.]+) of the page", text)]
passages = [float(x) for x in re.findall(r"follow probe: passage at ([\d.]+) of the page", text)]
check(heads and all(h <= 0.06 for h in heads), f"a reply that starts is set at the page's top ({heads})")
check(passages and all(0.29 <= p <= 0.37 for p in passages), f"a passage that ran low comes back to a third of the way down ({passages})")
fin = [float(x) for x in re.findall(r"voice ended at ([\d.]+)", "\n".join(lines))]
play = [float(x) for x in re.findall(r"voice started at ([\d.]+)", "\n".join(lines))]
waits = []
for f in fin:
    nxt = [p for p in play if p >= f]
    if nxt: waits.append(round(nxt[0] - f, 2))
check(waits and max(waits) <= 1.5, f"the next reply starts within 1.5 s (waits {waits})")
kept = [l for l in lines if "kept still, a reply landed above" in l]
check(kept, f"a reply landing above the one playing does not push it down ({len(kept)} kept still)")
print("FAIL" if fails else "PASS")
sys.exit(1 if fails else 0)
PY
