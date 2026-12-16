#!/bin/bash
# How smooth the Tape is (12/6, Adam: "extremely slow and jittery when
# dragging the window or the tape or the text"). Launches a COPY of the built
# app (its own bundle id, its own queue, volume 0) on the Tape with 12 long
# replies (lists, bold, a code block, word timings), plays, drags the tape
# slowly back and forth, lets it play, goes to Reading and drags there, and
# prints the app's own numbers:
#   main turns: how late a 1/120 s timer on the main thread came (a late turn
#               is a stutter: the window, the tape and the words all wait)
#   frames:     the Tape's own frames, their gaps and the cost of building one
#
#   tests/run-tape-perf.sh [path/to/SpeakySpeak.app] [queue folder to copy instead]
set -u
cd "$(dirname "$0")/.."
APP=${1:-SpeakySpeak.app}
SRC=${2:-}
ID=com.adamraabe.SpeakySpeak.tapeperf
TMP=$(mktemp -d)
cleanup() { [ -n "${PID:-}" ] && kill "$PID" 2>/dev/null; defaults delete "$ID" >/dev/null 2>&1; rm -rf "$TMP"; }
trap cleanup EXIT
[ -x "$APP/Contents/MacOS/SpeakySpeak" ] || { echo "FAIL: no built app at $APP"; exit 1; }
cp -R "$APP" "$TMP/Test.app"
/usr/libexec/PlistBuddy -c "Set CFBundleIdentifier $ID" "$TMP/Test.app/Contents/Info.plist"
codesign --force --deep -s - "$TMP/Test.app" >/dev/null 2>&1
R="$TMP/root"; mkdir -p "$R/queue"
if [ -n "$SRC" ]; then
  cp "$SRC"/*.json "$SRC"/*.m4a "$R/queue/" 2>/dev/null
  for f in "$SRC"/*.done; do [ -e "$f" ] && cp "$f" "$R/queue/"; done
else
  ffmpeg -loglevel error -f lavfi -i anullsrc=r=24000:cl=mono -t 90 -c:a aac "$TMP/s.m4a" || exit 1
  /usr/bin/python3 - "$R/queue" "$TMP/s.m4a" <<'PY'
import json, sys, time, shutil, random
q, audio = sys.argv[1], sys.argv[2]
random.seed(7)
vocab = ("the tape plays each reply as it lands and the voice reads every word while the page "
         "follows along with bullets bold text and a little code so the reader has something real to show").split()
now = int(time.time()) - 3000
for k in range(12):
    sid = ["aaaa1111", "bbbb2222", "cccc3333"][k % 3]
    paras = []
    for p in range(5):
        if p % 2:
            paras.append("\n".join(f"- **Point {p}{j}:** " + " ".join(random.choice(vocab) for _ in range(18)) for j in range(3)))
        else:
            paras.append(" ".join(random.choice(vocab) for _ in range(45)) + ".")
    paras.insert(2, "```\n./build.sh --no-install\n```")
    md = "\n\n".join(paras)
    spoken = [w for w in md.replace("**", "").replace("-", " ").split() if not w.startswith("`") and w != "./build.sh"]
    words, t = [], 0.0
    for w in ["demo", "session", ".", "[1:00", "pm]"] + spoken:
        words.append({"w": w, "s": round(t, 3), "e": round(t + 0.25, 3)}); t += 0.3
    id_ = f"{now + k * 60}-{sid}"
    json.dump({"session": sid, "project": "demo", "title": f"demo {sid[:4]}", "preview": " ".join(spoken[:20]),
               "text": " ".join(spoken), "md": md, "words": words, "created": now + k * 60}, open(f"{q}/{id_}.json", "w"))
    shutil.copy(audio, f"{q}/{id_}.m4a")
PY
fi
defaults write "$ID" deckLook tape
defaults write "$ID" volume -float 0
EV="open@1;key space@2.5;state@5;sdrag -400 3@6;sdrag 400 3@10;state@13.5;key three@16;sdrag -200 2@20;state@23;key two@24"
SPEAKYSPEAK_TAPE_PERF=1 SPEAKYSPEAK_TAPE_EVENTS="$EV" SPEAKYSPEAK_TEST_MIC=/nonexistent/mic \
  SPEAKYSPEAK_SPEECH_ROOT="$R" "$TMP/Test.app/Contents/MacOS/SpeakySpeak" >/dev/null 2>&1 &
PID=$!
if [ -n "${PERF_SAMPLE:-}" ]; then
  # a profile of the main thread during the first slow drag
  for _ in $(seq 1 300); do grep -q "${PERF_SAMPLE_AFTER:-slow drag}" "$R/deck.log" 2>/dev/null && break; sleep 0.1; done
  sleep "${PERF_SAMPLE_DELAY:-0}"
  sample "$PID" "${PERF_SAMPLE_SECS:-2.5}" -file "$PERF_SAMPLE" >/dev/null 2>&1
fi
sleep ${PERF_SECONDS:-25}
kill "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; PID=
[ -n "${PERF_LOG:-}" ] && cp "$R/deck.log" "$PERF_LOG"
grep -E "tape perf|tape test|tape state" "$R/deck.log" | sed 's/^[0-9-]* //'
