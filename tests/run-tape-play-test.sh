#!/bin/bash
# The Tape plays in its own order (docs/TAPE-BUILD.md §3 rules 2-4), in the
# real app, with real (silent) audio files.
#
# Launches a COPY of the built app with its own bundle id (its preferences
# never touch the real app's) set to Settings ▸ Player ▸ Look: Tape, and its
# own queue folder (SPEAKYSPEAK_SPEECH_ROOT), and reads its deck.log:
#
#   1. caught up, replies land one by one while one plays: each plays as it
#      lands, then the rest one after another in the order they finished
#      (the list's newest-first order would play the last one first)
#   2. a backlog when the deck starts and a fresh reply: auto-play starts at
#      the oldest reply not heard (§9), then carries on along the tape
#   3. paused before a relaunch, a reply lands: the pause holds (rule 3)
#   4. by hand: clicks, keys, a drag that only moves the view, Keep only the newest
#   5. the end of a reply: the tape stays at its end until the next starts
#
#   tests/run-tape-play-test.sh [path/to/SpeakySpeak.app]
set -u
cd "$(dirname "$0")/.."
APP=${1:-SpeakySpeak.app}
ID=com.adamraabe.SpeakySpeak.tapetest
TMP=$(mktemp -d)
cleanup() {
  [ -n "${PID:-}" ] && kill "$PID" 2>/dev/null
  defaults delete "$ID" >/dev/null 2>&1
  rm -rf "$TMP"
}
trap cleanup EXIT
FAILS=0
check() { if [ "$1" -eq 0 ]; then echo "  ok    $2"; else echo "  FAIL  $2"; FAILS=$((FAILS+1)); fi; }

[ -x "$APP/Contents/MacOS/SpeakySpeak" ] || { echo "FAIL: no built app at $APP (run ./build.sh --no-install)"; exit 1; }
cp -R "$APP" "$TMP/Test.app"
/usr/libexec/PlistBuddy -c "Set CFBundleIdentifier $ID" "$TMP/Test.app/Contents/Info.plist"
codesign --force --deep -s - "$TMP/Test.app" >/dev/null 2>&1
if command -v ffmpeg >/dev/null; then
  ffmpeg -loglevel error -f lavfi -i anullsrc=r=24000:cl=mono -t 2.5 -c:a aac "$TMP/silence.m4a" || { echo "FAIL: ffmpeg"; exit 1; }
else
  echo "FAIL: ffmpeg is needed for the silent clips"; exit 1
fi

# root, id, created(epoch), session
reply() {
  mkdir -p "$1/queue"
  cp "$TMP/silence.m4a" "$1/queue/.$2.m4a"
  printf '{"session":"%s","project":"test","title":"%s","preview":"p","text":"t","created":%s}\n' "$4" "$4" "$3" > "$1/queue/.$2.json"
  mv "$1/queue/.$2.m4a" "$1/queue/$2.m4a"; mv "$1/queue/.$2.json" "$1/queue/$2.json"
}
start_deck() {   # root
  mkdir -p "$1/queue"
  SPEAKYSPEAK_TEST_MIC=/nonexistent/mic SPEAKYSPEAK_SPEECH_ROOT="$1" "$TMP/Test.app/Contents/MacOS/SpeakySpeak" >/dev/null 2>&1 &
  PID=$!
  for _ in $(seq 1 40); do grep -q "deck started" "$1/deck.log" 2>/dev/null && break; sleep 0.25; done
}
stop_deck() { kill "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; PID=; }
wait_for() {   # root, pattern, seconds
  for _ in $(seq 1 $(( $3 * 4 ))); do grep -q "$2" "$1/deck.log" 2>/dev/null && return 0; sleep 0.25; done
  return 1
}
order() { grep -o "playing [^ ]*" "$1/deck.log" | awk '{print $2}' | tr '\n' ' ' | sed 's/ $//'; }

defaults write "$ID" deckLook tape
defaults write "$ID" replyOrder newest

NOW=$(date +%s)
echo "1. caught up: each reply plays as it lands, then in the order they finished"
R1="$TMP/r1"
start_deck "$R1"
reply "$R1" "$((NOW+1))-a" $((NOW+1)) web
wait_for "$R1" "playing $((NOW+1))-a" 8; check $? "a reply landing at the end plays at once"
reply "$R1" "$((NOW+2))-b" $((NOW+2)) mail
sleep 0.4
reply "$R1" "$((NOW+3))-c" $((NOW+3)) web
wait_for "$R1" "playing $((NOW+3))-c" 14
[ "$(order "$R1")" = "$((NOW+1))-a $((NOW+2))-b $((NOW+3))-c" ]; check $? "then one after another, oldest first ($(order "$R1"))"
reply "$R1" "$((NOW+4))-d" $((NOW+4)) mail
wait_for "$R1" "playing $((NOW+4))-d" 8; check $? "caught up again: the next to land plays too"
stop_deck

echo "2. a backlog at start and a fresh reply: the oldest not heard plays first"
R2="$TMP/r2"
reply "$R2" "$((NOW-900))-old1" $((NOW-900)) web
reply "$R2" "$((NOW-800))-old2" $((NOW-800)) mail
reply "$R2" "$((NOW-5))-fresh" $((NOW-5)) web
start_deck "$R2"
wait_for "$R2" "playing $((NOW-5))-fresh" 30   # three 2.5 s clips; slow under a full verify.sh
[ "$(order "$R2")" = "$((NOW-900))-old1 $((NOW-800))-old2 $((NOW-5))-fresh" ]; check $? "oldest first, then along the tape ($(order "$R2"))"
stop_deck

echo "3. paused before a relaunch, a reply lands: the pause holds"
R3="$TMP/r3"
reply "$R3" "$((NOW-600))-p" $((NOW-600)) web
reply "$R3" "$((NOW-5))-q" $((NOW-5)) mail
defaults write "$ID" pausedReply -dict id "$((NOW-600))-p" at -float 1.0
start_deck "$R3"
wait_for "$R3" "restored $((NOW-600))-p paused" 8; check $? "the paused reply came back paused"
sleep 3
! grep -q "playing " "$R3/deck.log"; check $? "nothing played"
stop_deck

echo "4. by hand: a click on a block, Next reply, a drag that only looks, a click, space, Keep only the newest"
ffmpeg -loglevel error -f lavfi -i anullsrc=r=24000:cl=mono -t 8 -c:a aac "$TMP/long.m4a"
R4="$TMP/r4"
for k in 1 2 3 4; do
  reply "$R4" "$((NOW-1000+k))-h$k" $((NOW-1000+k)) web
  cp "$TMP/long.m4a" "$R4/queue/$((NOW-1000+k))-h$k.m4a"
done
H() { echo "$((NOW-1000+$1))-h$1"; }
mkdir -p "$R4/queue"
SPEAKYSPEAK_TAPE_EVENTS="open@1;tap 1@3;state@3.6;key sright@5;drag -60@7;state@8;tap 3@8.5;state@9;key space@9.5;state@10;key space@10.5;state@11;key space@11.5;keep 2@12" \
  SPEAKYSPEAK_TEST_MIC=/nonexistent/mic SPEAKYSPEAK_SPEECH_ROOT="$R4" "$TMP/Test.app/Contents/MacOS/SpeakySpeak" >/dev/null 2>&1 &
PID=$!
wait_for "$R4" "keep the newest" 20
sleep 1.5
stop_deck
[ -n "${TAPE_TEST_LOG:-}" ] && cp "$R4/deck.log" "$TAPE_TEST_LOG"
S() { grep "tape state" "$R4/deck.log" | sed -n "$1p"; }
! grep -q "playing $(H 1)\|playing $(H 2)\|playing $(H 3)\|playing $(H 4)" <(sed -n '1,/click on block/p' "$R4/deck.log"); check $? "nothing played by itself before the click (an old backlog)"
grep -A3 "click on block 1" "$R4/deck.log" | grep -q "playing $(H 2)"; check $? "a click on a block plays it"
S 1 | grep -q "current $(H 2) at [345]\."; check $? "...from the spot clicked, its middle ($(S 1 | grep -o 'at [0-9.]*'))"
grep -B3 "key sright" "$R4/deck.log" | grep -q "playing $(H 3)"; check $? "⇧→ plays the next reply"
[ -f "$R4/queue/$(H 2).done" ] || [ -f "$R4/queue/.undo/$(H 2).done" ]; check $? "...and the reply it skipped counts as heard"
! sed -n '/drag -60/,/click on block 3/p' "$R4/deck.log" | grep -Eq " (playing|paused) [0-9]"; check $? "a drag only moves the view: the voice carries on"
S 2 | grep -q "current $(H 3) .*playing yes.*view away yes"; check $? "...the same reply, playing, the view moved off the playhead"
grep -A3 "click on block 3" "$R4/deck.log" | grep -q "playing $(H 4)"; check $? "a click on the moved tape plays that reply"
S 3 | grep -q "current $(H 4) at [345]\..*playing yes"; check $? "...from the spot clicked ($(S 3 | grep -o 'at [0-9.]*'))"
grep -B2 "key space used" "$R4/deck.log" | grep -q "paused $(H 4)"; check $? "space pauses"
S 4 | grep -q "playing no"; check $? "...and the tape says paused"
S 5 | grep -q "playing yes"; check $? "space again plays on"
grep -q "keep the newest 2: 2 reply" "$R4/deck.log"; check $? "⋯ ▸ Keep only the newest 2: the two oldest go"
[ "$(ls "$R4/queue"/*.json 2>/dev/null | wc -l | tr -d ' ')" = 2 ] && [ -f "$R4/queue/$(H 4).json" ] && [ -f "$R4/queue/$(H 3).json" ]; check $? "...and the two newest stay ($(ls "$R4/queue"/*.json | xargs -n1 basename | tr '\n' ' '))"

echo "5. a reply played to its end: the tape stays at its end until the next starts"
R5="$TMP/r5"
reply "$R5" "$((NOW-990))-e1" $((NOW-990)) web
reply "$R5" "$((NOW-980))-e2" $((NOW-980)) web
SPEAKYSPEAK_TAPE_EVENTS="open@0.5;tap 0@1.5;state@2.9;state@3.1;state@3.3;state@3.5;state@3.7;state@3.9;state@4.1" \
  SPEAKYSPEAK_TEST_MIC=/nonexistent/mic SPEAKYSPEAK_SPEECH_ROOT="$R5" "$TMP/Test.app/Contents/MacOS/SpeakySpeak" >/dev/null 2>&1 &
PID=$!
wait_for "$R5" "playing $((NOW-980))-e2" 12; check $? "the next reply plays on"
sleep 1
stop_deck
E5=$(grep 'tape state' "$R5/deck.log" | grep -o 'current [^ ]* at [0-9.]*, playing [a-z]*' | sed 's/current [0-9]*-//' | tr '\n' ';')
grep -q "tape state: current $((NOW-990))-e1 at 2\.[3-9].*playing no" "$R5/deck.log"; check $? "between the two, the first rests at its end ($E5)"
! grep -q "tape state: current $((NOW-990))-e1 at 0\.[0-4].*playing no" "$R5/deck.log"; check $? "...never back at its start"

[ "$FAILS" -eq 0 ] && echo "TAPE PLAY: ALL GREEN" || echo "TAPE PLAY: $FAILS FAILED"
[ "$FAILS" -eq 0 ]
