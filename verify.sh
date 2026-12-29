#!/bin/bash
# verify.sh — the releasability gate. Green or you do not ship.
#
# Run it before any release (human or loop). The feedback loop's execution
# mode refuses to ship on anything but a clean exit here (PLAN-LAUNCH.md
# §2.4/§2.5). Steps, in order of cheapness:
#   1. shell + python syntax on the hooks
#   2. the new app's build (rebuild/Mac/build.sh --no-install, never installed)
#      and swift test (the shared rules: playlist, library, page, one voice)
#   3. the hook, settings-merge, update and fresh-install tests (tests/*.sh)
#   4. every ```json block in INSTALL.md parses (the copy-paste settings
#      snippet must never ship malformed)
#   5. launch smoke: a demo copy of the new build, silent, stays alive 5 s; then the
#      whole way of a reply, hook, voice and app, with the sound itself measured
#   6. docs in sync and 7. the guide covers every control (below)
#
#   ./verify.sh          everything, about 10 minutes
#   ./verify.sh docs     steps 4 and 6 only, a second (the texts)
set -u
cd "$(dirname "$0")"
DOCS_ONLY=0; [ "${1:-}" = docs ] && DOCS_ONLY=1
FAILED=0
FAILED_STEPS=()
step() { echo; echo "=== $1 ==="; }
res() { if [ "$1" -eq 0 ]; then echo "--- PASS: $2"; else echo "--- FAIL: $2"; FAILED=1; FAILED_STEPS+=("$2"); fi }

if [ "$DOCS_ONLY" = 0 ]; then
step "1. syntax: hooks + daemon"
bash -n hooks/speak-reply.sh;                    res $? "bash -n speak-reply.sh"
[ -f hooks/session-end.sh ] && { bash -n hooks/session-end.sh; res $? "bash -n session-end.sh"; }
if [ -f hooks/tts-daemon.py ]; then python3 -m py_compile hooks/tts-daemon.py; res $? "py_compile tts-daemon.py"; fi

step "2. build and the core tests (the new app, Version 3 on)"
rebuild/Mac/build.sh --no-install > /tmp/speakyspeak-verify-build.log 2>&1
res $? "rebuild/Mac/build.sh --no-install (log: /tmp/speakyspeak-verify-build.log)"
( cd rebuild && swift test --disable-keychain > /tmp/speakyspeak-verify-swift.log 2>&1 )
res $? "swift test: the playlist rules, the library, the page, one voice (log: /tmp/speakyspeak-verify-swift.log)"

step "3. hook, install and update tests"
# The frozen app's own tests (panel drag, tape, follow, play-smooth, phone
# device, play one, pause-relaunch, mic, channel, SDK fallback) tested an app
# that is no longer shipped; they stay in tests/ for its history, not run here.
bash tests/run-hook-tests.sh
res $? "tests/run-hook-tests.sh"
if ls "$HOME"/.claude/projects/*/*.jsonl >/dev/null 2>&1; then
  python3 tests/replay-hook.py
  res $? "tests/replay-hook.py (real sessions through the hook again: every answer whole, and once)"
fi
bash tests/run-newer-test.sh
res $? "tests/run-newer-test.sh (an older build never goes over a newer one)"
bash tests/run-wire-tests.sh
res $? "tests/run-wire-tests.sh (settings.json add-only merge)"
bash tests/run-update-tests.sh
res $? "tests/run-update-tests.sh (updates keep the user's own changes)"
bash tests/run-quit-test.sh
res $? "tests/run-quit-test.sh (Quit and Update end the app)"
bash -n scripts/update.sh && bash -n scripts/keep-edited-hooks.sh && bash -n scripts/get-app.sh
res $? "bash -n update.sh + keep-edited-hooks.sh + get-app.sh"
bash tests/run-setup-tests.sh
res $? "tests/run-setup-tests.sh (a stranger's install, in an empty home)"
bash tests/keep-numbers-test.sh
res $? "tests/keep-numbers-test.sh (numbers under a bullet stay numbers in the terminal)"
[ -f scripts/loop/test/test_feedback.py ] && { /usr/bin/python3 scripts/loop/test/test_feedback.py > /tmp/speakyspeak-verify-desk.log 2>&1; res $? "scripts/loop/test/test_feedback.py (the feedback desk; log: /tmp/speakyspeak-verify-desk.log)"; }
bash tests/guide-gate-test.sh
res $? "tests/guide-gate-test.sh (the guide gate catches a planted gap)"

fi
step "4. INSTALL.md JSON blocks parse"
JB=0; JBAD=0
while IFS= read -r block; do
  JB=$((JB+1))
  # A block may be a full document or a deliberate merge-fragment
  # ("hooks": {...} to paste inside settings.json) — wrap fragments in
  # braces before judging them.
  printf '%s' "$block" | python3 -c '
import json,sys
raw=sys.stdin.read().replace("\x01","\n")
try:
    json.loads(raw)
except json.JSONDecodeError:
    json.loads("{"+raw+"}")' || JBAD=$((JBAD+1))
done < <(awk '/^```json/{f=1;b="";next} /^```/{if(f){print b;f=0};next} f{b=b $0 "\x01"}' INSTALL.md)
echo "checked $JB json block(s), $JBAD bad"
[ "$JB" -gt 0 ] && [ "$JBAD" -eq 0 ]; res $? "INSTALL.md json blocks"

if [ "$DOCS_ONLY" = 0 ]; then
step "5. launch smoke, and is it heard"
# a demo copy with an id, a home and settings of its own, silent and in the background: alive after
# 5 s. (Until 25 Dec it ran under the real app's id: it put a window on the screen, wrote into the
# real app's settings and took away the mark that keeps a quit app quit.)
SMOKE_T=$(mktemp -d); source tests/copy-app.sh; mkdir -p "$SMOKE_T/home/Library/Logs"
app_copy "$PWD/rebuild/Mac/build/Build/Products/Release/SpeakySpeak.app" "$SMOKE_T/SpeakySpeak.app" com.adamraabe.speakyspeak.smoke
CFFIXED_USER_HOME="$SMOKE_T/home" "$SMOKE_T/SpeakySpeak.app/Contents/MacOS/SpeakySpeak" -demo -demoMany -silent -demoHidden >/dev/null 2>&1 &
SMOKE=$!
sleep 5
ALIVE=0; kill -0 "$SMOKE" 2>/dev/null && ALIVE=1
kill "$SMOKE" 2>/dev/null; wait "$SMOKE" 2>/dev/null; rm -rf "$SMOKE_T"; app_forget com.adamraabe.speakyspeak.smoke
[ "$ALIVE" -eq 1 ]; res $? "a demo copy is still running after 5 s"

bash tests/run-heard-test.sh
res $? "tests/run-heard-test.sh (each reply comes out whole, once, in turn: the sound itself is measured)"
bash tests/run-upgrade-test.sh
res $? "tests/run-upgrade-test.sh (an update from the last release loses nothing, there or back)"
STILL=$(bash tests/run-still-test.sh); R=$?; echo "$STILL"
# on a very busy Mac it may see too few pictures to say (??): only then, once more
[ $R != 0 ] && ! grep -qE "^ *FAIL" <<< "$STILL" && { echo "  too little seen: once more"; bash tests/run-still-test.sh; R=$?; }
res $R "tests/run-still-test.sh (nothing in sight moves when a reply lands)"
fi
step "6. docs in sync"
# Docs rot silently: the site advertised per-row reorder chevrons for hours
# after they were deleted, and claimed "never mid-turn noise" after the
# as-it-works modes shipped (both caught by hand 2026-08-23, which is why this
# step exists). These are the checks a machine can actually make; the judgment
# calls still belong to whoever ships. Keep RETIRED growing as features go.
DOCS="README.md INSTALL.md GUIDE.md CHANGELOG.md site/index.html"
DFAIL=0

# every doc a doc links to must exist
for f in $DOCS; do
  for link in $(grep -oE '\]\(([A-Z][A-Za-z]*\.md)\)' "$f" 2>/dev/null | tr -d '])(' ); do
    [ -f "$link" ] || { echo "  $f links to missing $link"; DFAIL=$((DFAIL+1)); }
  done
done

# the release notes must mention the version we are about to ship
V=$(cat VERSION)
grep -q "^## $V " CHANGELOG.md || { echo "  CHANGELOG.md has no '## $V' entry"; DFAIL=$((DFAIL+1)); }

# what it needs is said in every place someone meets it before installing
for f in README.md INSTALL.md setup.sh scripts/doctor.sh site/index.html site/howto/index.html; do
  [ -f "$f" ] || continue
  grep -q "15\.6" "$f" && grep -qi "command line tools" "$f" || { echo "  $f does not state the requirements (macOS 15.6, command line tools)"; DFAIL=$((DFAIL+1)); }
done
# the site names the newest version (1.2.28 and 1.2.29 went out with its pill still on 1.2.27;
# since the Version 3 site, 12/13, it says "Version N" by the Install button instead of a pill)
if [ -f site/index.html ]; then
  grep -q -e "new in $V<" -e "Version $V\b" site/index.html || { echo "  site/index.html does not name Version $V"; DFAIL=$((DFAIL+1)); }
fi

# Phrases describing things the app no longer does. CHANGELOG is deliberately
# exempt: it is a dated record of what shipped when, and its old entries are
# SUPPOSED to describe the app as it was. Rewriting them to match today would
# destroy the thing a changelog is for (changelog discipline: corrections
# append, never rewrite). Caught the first time this list met a 1.0.0 entry.
CURRENT_DOCS=$(echo "$DOCS" | tr ' ' '\n' | grep -v '^CHANGELOG.md$' | tr '\n' ' ')
while IFS='|' read -r pat why; do
  [ -z "$pat" ] && continue
  for f in $CURRENT_DOCS; do
    grep -qi -- "$pat" "$f" 2>/dev/null && { echo "  $f still says '$pat' ($why)"; DFAIL=$((DFAIL+1)); }
  done
done <<'RETIRED'
move up or down|per-row reorder chevrons were removed in 1.2.0
play earlier|per-row reorder chevrons were removed in 1.2.0
never mid-turn noise|the as-it-works read modes shipped in 1.1.x
Order groups|the group-order control was cut before 1.2.0 shipped
Project or repo|grouping by project was cut before 1.2.0 shipped
or a speaker icon|the alternate menu-bar icon set was removed in 1.2.4
Settings window or the panel|Speed/Volume/Mute left Settings in 1.2.4
Menu bar icon|the menu-bar icon picker was removed in 1.2.4
Frosted (classic)|panel styles became Classic/Glassy/Glassier in 1.2.5
switch it to the classic frosted|panel styles became Classic/Glassy/Glassier in 1.2.5
Liquid Glass or classic frosted|panel styles became Classic/Glassy/Glassier in 1.2.5
reading panel|renamed the mini player in 1.2.5
macOS 14|the stated minimum became 15.6 in 1.2.11 (the build needs the macOS 26 SDK)
timestamp rule|the hook stamps every reply itself since 1.2.8; no CLAUDE.md rule needed
queue badge|the menu-bar count became a dot in 1.2.26
queue-count badge|the menu-bar count became a dot in 1.2.26
brew install|Homebrew stopped being needed in 1.2.30
step 7|INSTALL.md has four steps since 1.2.30
how many are waiting|the menu-bar count became a dot in 1.2.26
Glassier|the glass looks were removed 2026-11-29: one opaque card
Accent colour|the accent slider was removed 2026-11-29: one terracotta
Read scripted runs too|its Settings switch was removed 2026-11-29 (the speak-headless knob stays)
Email draft|the report buttons are Email and Ask Claude since 2026-11-29
Settings ▸ Appearance ▸ Glow|the glow was removed 2026-11-29
the Playlist|the Playlist button went in Version 9: Plays, By time / By session and the list's own menu
Clear up|the Clear up menu went in Version 9: the list's own menu, and selecting several
Group by session|it is By session since Version 9
RETIRED

# the guide has to actually cover what Adam asked it to cover
for must in "showMessageTimestamps" "speak-when" "All new replies" "hi@speakyspeak.com"; do
  grep -q -- "$must" GUIDE.md || { echo "  GUIDE.md no longer mentions $must"; DFAIL=$((DFAIL+1)); }
done

# The guide keeps up with the app (Adam, 2026-10-04: "always make sure it's up
# to date"). Every control the app shows (tests/guide-coverage.py lists where) and every ~/.claude knob
# the hook or the app reads must be named in GUIDE.md, and the copy the app
# shows (Settings ▸ About ▸ How it works) must be this exact file. A new
# setting with no guide entry fails the release here, not in a user's hands.
if ! GUIDE_MISSING=$(python3 tests/guide-coverage.py); then          # until 25 Dec a check that broke counted as a pass
  echo "  tests/guide-coverage.py broke, so the guide wasn't checked"; DFAIL=$((DFAIL+1))
fi
if [ -n "$GUIDE_MISSING" ]; then
  while IFS= read -r m; do echo "  GUIDE.md does not explain the $m"; DFAIL=$((DFAIL+1)); done <<< "$GUIDE_MISSING"
fi
# (the new app, Version 3, has no copy of the guide inside it; the old app's check
# that its bundled GUIDE.md matched this one went with it)

echo "docs checked: $(echo $DOCS | wc -w | tr -d ' ') file(s), $DFAIL problem(s)"
[ "$DFAIL" -eq 0 ]; res $? "docs in sync"

echo
if [ "$FAILED" -eq 0 ]; then echo "VERIFY: ALL GREEN"; exit 0
else
  # Name what failed at the end: the tail is often all anyone sees (a 5 am
  # run under load printed only "VERIFY: FAILED", and the next runs were green).
  echo "VERIFY: FAILED (${#FAILED_STEPS[@]}):"
  for f in "${FAILED_STEPS[@]}"; do echo "  - $f"; done
  exit 1; fi
