#!/bin/bash
# Hook-contract fixture tests for hooks/speak-reply.sh.
#
# These four contracts have each regressed at least once in this project's
# history (see CLAUDE.md), so they are the floor any change to the hook must
# clear:
#   1. gate/race    — a mid-turn preamble followed by a tool call must NOT speak
#   2. gather       — a multi-entry turn speaks ALL its text entries (8/11 bug)
#   3. seen/resume  — a resumed turn never re-speaks what .seen recorded (8/12 bug)
#   4. queue contract — <epoch>-<sid>.m4a + .json with session/project/title/
#                       preview/text/created
#
# The REAL hook file is executed (hooks/speak-reply.sh), not a copy — the only
# test affordances are env: SPEAKYSPEAK_SPEECH_ROOT isolates the queue from any
# live deck, HOME points at an empty temp dir (no knob files, no kokoro binary,
# so the engine resolves to `say`), and PATH stubs replace say/open/afplay so
# nothing renders, launches, or plays.
#
# Runtime note: the negative tests (1, 3a, 24d) each wait out all 60 of the hook's
# looks — silence IS the pass condition — but ten times as fast. About a minute in all.
set -u
cd "$(dirname "$0")/.."
# The run that launches these tests may itself be a scripted Claude Code run
# (the feedback loop runs verify.sh under `claude -p`) or a quiet job; neither
# may leak into the hook under test.
unset CLAUDE_CODE_ENTRYPOINT SPEAKYSPEAK_QUIET
HOOK="$PWD/hooks/speak-reply.sh"

TDIR=$(mktemp -d)
trap 'rm -rf "$TDIR"' EXIT
STUB="$TDIR/bin"; THOME="$TDIR/home"; PROJ="$TDIR/myproject"
mkdir -p "$STUB" "$THOME/.claude" "$PROJ"

# --- stubs -----------------------------------------------------------------
cat > "$STUB/say" <<'EOF'
#!/bin/bash
out=""
while [ $# -gt 0 ]; do
  [ "$1" = "-o" ] && { out="$2"; shift; }
  shift
done
cat > /dev/null   # consume stdin like the real say
[ -n "$out" ] && printf 'FAKEAUDIO' > "$out"
EOF
cat > "$STUB/open"   <<'EOF'
#!/bin/bash
exit 0
EOF
cat > "$STUB/afplay" <<'EOF'
#!/bin/bash
exit 0
EOF
# the app "isn't running" in these tests, whatever this Mac has open
printf '#!/bin/bash\nexit 0\n' > "$STUB/lsappinfo"
chmod +x "$STUB/say" "$STUB/open" "$STUB/afplay" "$STUB/lsappinfo"

# The three tests that wait for silence sat through 60 looks half a second apart, two minutes of the
# run on a busy Mac. SOON=1 run_hook ... makes the same 60 looks ten times as fast (2026-12-25).
SOONBIN="$TDIR/soon"; mkdir -p "$SOONBIN"
printf '#!/bin/bash\n[ "$1" = 0.5 ] && exec /bin/sleep 0.05; exec /bin/sleep "$@"\n' > "$SOONBIN/sleep"; chmod +x "$SOONBIN/sleep"

SID_FULL="fixturesession0001"
SID=$(printf '%s' "$SID_FULL" | cut -c1-8)   # fixtures
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok   - $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL - $1"; }

run_hook() {  # $1 = transcript, $2 = speech root
  printf '{"transcript_path":"%s","session_id":"%s","cwd":"%s"}' "$1" "$SID_FULL" "$PROJ" \
    | env HOME="$THOME" PATH="${SOON:+$SOONBIN:}$STUB:$PATH" SPEAKYSPEAK_SPEECH_ROOT="$2" bash "$HOOK"
}

run_post() {  # $1 = transcript, $2 = speech root, $3 = speak-when mode
  printf '%s' "$3" > "$THOME/.claude/speak-when"
  printf '{"transcript_path":"%s","session_id":"%s","cwd":"%s","hook_event_name":"PostToolUse","tool_name":"Bash"}' \
    "$1" "$SID_FULL" "$PROJ" \
    | env HOME="$THOME" PATH="$STUB:$PATH" SPEAKYSPEAK_SPEECH_ROOT="$2" bash "$HOOK"
  rm -f "$THOME/.claude/speak-when"
}

# Replies open with a "[H:MM am] " stamp since 2026-09-03 (prompts do not);
# the tests compare the words, so strip it here.
untime() { sed -E '1s/^\[[0-9]+:[0-9][0-9] [ap]m\] //'; }
qtext() {  # $1 = speech root -> the text of the single queued manifest, or ""
  local j; j=$(ls "$1/queue/"*.json 2>/dev/null | head -1)
  [ -n "$j" ] && jq -r .text "$j" | untime
}

now() { date -u +%Y-%m-%dT%H:%M:%S.000Z; }

# jsonl builders
e_user()      { printf '{"type":"user","uuid":"%s","timestamp":"%s","message":{"content":"%s"}}\n' "$1" "$(now)" "$2"; }
e_toolresult(){ printf '{"type":"user","uuid":"%s","timestamp":"%s","message":{"content":[{"type":"tool_result","content":"r"}]}}\n' "$1" "$(now)"; }
e_metauser()  { printf '{"type":"user","isMeta":true,"uuid":"%s","timestamp":"%s","message":{"content":[{"type":"text","text":"meta"}]}}\n' "$1" "$(now)"; }
e_text()      { printf '{"type":"assistant","uuid":"%s","timestamp":"%s","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$1" "$(now)" "$2"; }
e_tooluse()   { printf '{"type":"assistant","uuid":"%s","timestamp":"%s","message":{"content":[{"type":"text","text":"%s"},{"type":"tool_use","name":"Bash","input":{}}]}}\n' "$1" "$(now)" "$2"; }

# --- test 1: preamble + tool call must stay silent (the Stop-event race) ----
echo "test 1: mid-turn preamble followed by a tool call does not fire the gate"
R1="$TDIR/root1"; T1="$TDIR/t1.jsonl"
{ e_user u1 "do the thing"
  e_tooluse a1 "Quick check on X before answering."
} > "$T1"
SOON=1 run_hook "$T1" "$R1"
if ls "$R1/queue/"*.m4a >/dev/null 2>&1; then bad "queue has audio; the preamble was spoken"
else ok "no audio queued"; fi
grep -q "no fresh text after polling" "$R1/hook.log" 2>/dev/null \
  && ok "hook logged the silent exit" || bad "expected 'no fresh text after polling' in hook.log"

# --- test 2: multi-entry turn gathers every text entry (the 8/11 bug) -------
echo "test 2: a multi-entry turn speaks all assistant text entries, not just the last"
R2="$TDIR/root2"; T2="$TDIR/t2.jsonl"
# T2 is reused by tests 3a, 3b and 15-20. The hook's fast-flush gate only takes
# a reply under 120s old, and the two 30s silent waits (tests 1 and 3a) plus a
# loaded machine can push test 15 past that: on 2026-11-08 (load average 145,
# several 5 am jobs at once) tests 15, 17, 18, 19 and 20 failed "no fresh text"
# while the hook was fine. fresh_t2 rewrites the same entries with a new
# timestamp, so each later test reads a reply that just landed, as in real use.
fresh_t2() {
  { e_user u1 "do the thing"
    e_text a1 "First part."
    e_tooluse a2 ""
    e_toolresult u2
    e_text a3 "Second part."
  } > "$T2"
}
fresh_t2
run_hook "$T2" "$R2"
J2=$(ls "$R2/queue/"*.json 2>/dev/null | head -1)
if [ -n "$J2" ]; then
  GOT=$(jq -r .text "$J2" | untime)
  WANT=$'First part.\n\nSecond part.'   # entries join with a blank line; the cleaner collapses spaces per line, never newlines
  if [ "$GOT" = "$WANT" ]; then ok "gathered both entries"
  else bad "text is '$GOT', expected both entries joined by a blank line"; fi
else bad "no queue manifest produced"; fi

# --- test 3a: fully-seen turn stays silent on a re-fired Stop ---------------
echo "test 3a: a turn whose final uuid is already in .seen is not re-spoken"
R3="$TDIR/root3"; mkdir -p "$R3"
printf 'a3' > "$R3/.seen-$SID"
SOON=1 run_hook "$T2" "$R3"
if ls "$R3/queue/"*.m4a >/dev/null 2>&1; then bad "re-spoke an already-seen turn"
else ok "stayed silent"; fi

# --- test 3b: resumed turn (meta injection, no real user msg) speaks ONLY the new text
echo "test 3b: a resumed turn speaks only entries after the .seen boundary"
R4="$TDIR/root4"; T4="$TDIR/t4.jsonl"; mkdir -p "$R4"
printf 'a3' > "$R4/.seen-$SID"
{ cat "$T2"
  e_metauser m1
  e_text a4 "Fourth part."
} > "$T4"
run_hook "$T4" "$R4"
J4=$(ls "$R4/queue/"*.json 2>/dev/null | head -1)
if [ -n "$J4" ]; then
  GOT=$(jq -r .text "$J4" | untime)
  if [ "$GOT" = "Fourth part." ]; then ok "spoke only the post-seen entry"
  else bad "text is '$GOT', expected 'Fourth part.' — the 8/12 repeat bug is back"; fi
else bad "no queue manifest produced for the resumed turn"; fi

# --- test 4: the queue contract ---------------------------------------------
echo "test 4: queue contract — <epoch>-<sid>.m4a + full manifest"
A2=$(ls "$R2/queue/"*.m4a 2>/dev/null | head -1)
if [ -n "$A2" ] && basename "$A2" | grep -Eq "^[0-9]{10}-${SID}\.m4a$"; then
  ok "audio filename matches <epoch>-<sid>.m4a"
else bad "audio filename '$(basename "${A2:-none}")' violates the contract"; fi
if [ -n "${J2:-}" ] && jq -e 'has("session") and has("project") and has("title") and has("preview") and has("text") and (.created|type=="number")' "$J2" >/dev/null 2>&1; then
  ok "manifest carries session/project/title/preview/text/created"
else bad "manifest is missing contract fields"; fi
if [ -n "${J2:-}" ] && [ "$(jq -r .project "$J2")" = "myproject" ]; then
  ok "project field derives from cwd"
else bad "project field wrong"; fi

# --- test 5: mid-run speech is OFF by default ------------------------------
# The PostToolUse registration ships wired but inert: with no speak-when file
# (or "end"), a tool call must produce absolute silence. This is what makes the
# feature safe to install for everyone.
echo "test 5: PostToolUse stays silent in the default \"end\" mode"
R5="$TDIR/root5"; T5="$TDIR/t5.jsonl"
{ e_user u1 "do the thing"
  e_text a1 "This preamble is comfortably longer than the fifteen word floor, so only the mode can be keeping it quiet."
  e_tooluse a2 ""
  e_toolresult u2
} > "$T5"
run_post "$T5" "$R5" "end"
if ls "$R5/queue/"*.m4a >/dev/null 2>&1; then bad "spoke mid-run while mode was end"
else ok "silent in end mode"; fi
[ -f "$R5/.seen-$SID" ] && bad "end mode moved the .seen mark" || ok "left .seen untouched"

# --- test 6: mode=all speaks a mid-run entry -------------------------------
echo "test 6: PostToolUse in \"all\" mode speaks the mid-run entry"
R6="$TDIR/root6"
run_post "$T5" "$R6" "all"
if [ "$(qtext "$R6")" = "This preamble is comfortably longer than the fifteen word floor, so only the mode can be keeping it quiet." ]; then
  ok "spoke the mid-run entry"
else bad "text is '$(qtext "$R6")'"; fi

# --- test 7: THE GUARD — mid-run must never swallow the final reply --------
# This hook runs async, so the turn's real answer can land in the transcript
# while it is still rendering. If the mid-run path spoke or .seen-marked that
# answer, Stop would skip it and the reply would never be read aloud at all.
# Only text already followed by a tool call is eligible.
echo "test 7: a final reply present in the transcript is not taken by the mid-run path"
R7="$TDIR/root7"; T7="$TDIR/t7.jsonl"
{ cat "$T5"
  e_text a3 "THE FINAL ANSWER."
} > "$T7"
run_post "$T7" "$R7" "all"
GOT7=$(qtext "$R7")
case $GOT7 in
  *"THE FINAL ANSWER"*) bad "mid-run path spoke the final reply — Stop would now skip it" ;;
  "") bad "mid-run path went silent; expected the eligible preamble" ;;
  *) ok "spoke only the pre-tool-call text" ;;
esac
[ "$(cat "$R7/.seen-$SID" 2>/dev/null)" = "a3" ] \
  && bad ".seen was advanced onto the final reply" || ok "left the final reply unmarked"

# --- test 8: Stop after a mid-run speak reads the remainder, once ----------
echo "test 8: Stop after a mid-run speak reads only what is left"
run_hook "$T7" "$R7"
N8=$(ls "$R7/queue/"*.json 2>/dev/null | wc -l | tr -d " ")
LAST8=$(ls -t "$R7/queue/"*.json 2>/dev/null | head -1)
if [ "$N8" = "2" ] && [ "$(jq -r .text "$LAST8" | untime)" = "THE FINAL ANSWER." ]; then
  ok "Stop spoke the final reply and nothing else"
else bad "expected 2 queued items ending in the final reply; got $N8, last='$(jq -r .text "$LAST8" 2>/dev/null)'"; fi

# --- test 9: substantial mode drops short filler, keeps the real line ------
echo "test 9: \"substantial\" mode skips the short connective lines"
R9="$TDIR/root9"; T9="$TDIR/t9.jsonl"
{ e_user u1 "do the thing"
  e_text a1 "Still there."
  e_tooluse a2 ""
  e_toolresult u2
  e_text a3 "Double-press the power button a few times now, because the capture is running for about thirty seconds."
  e_tooluse a4 ""
  e_toolresult u3
} > "$T9"
run_post "$T9" "$R9" "substantial"
GOT9=$(qtext "$R9")
case $GOT9 in
  *"Still there"*) bad "short filler was spoken: '$GOT9'" ;;
  *"Double-press the power button"*) ok "kept the instruction, dropped the filler" ;;
  *) bad "text is '$GOT9'" ;;
esac

# --- test 10: a task-notification injection is NOT a turn boundary ---------
# Background subagents finishing mid-turn inject type:"user" entries with
# origin.kind:"task-notification" and string content — no isMeta, no
# tool_result, so they matched realuser and truncated the gather (2026-08-25
# audit: reproduced the 8/11 content-loss class on multi-agent sessions).
e_tasknotify() { printf '{"type":"user","uuid":"%s","timestamp":"%s","promptSource":"system","origin":{"kind":"task-notification"},"message":{"content":"<task-notification>agent done</task-notification>"}}\n' "$1" "$(now)"; }
echo "test 10: a task-notification entry does not truncate the gather"
R10="$TDIR/root10"; T10="$TDIR/t10.jsonl"
{ e_user u1 "do the thing"
  e_text a1 "PART ONE of the answer."
  e_tooluse a2 ""
  e_toolresult u2
  e_tasknotify n1
  e_text a3 "PART TWO of the answer."
} > "$T10"
run_hook "$T10" "$R10"
GOT10=$(qtext "$R10")
WANT10=$'PART ONE of the answer.\n\nPART TWO of the answer.'
if [ "$GOT10" = "$WANT10" ]; then ok "both parts spoken across the injection"
else bad "text is '$GOT10' — the injection was read as a turn boundary"; fi

# --- test 11: concurrent PostToolUse + Stop never share an id ---------------
# Same-second TOCTOU: with the render in flight the final names don't exist
# yet, so both hooks used to claim the same stamp and one reply silently
# overwrote the other (~coin flip at <0.15s spacing, reproduced 2026-08-25).
# A slow say stub holds the render open so the two runs genuinely overlap.
echo "test 11: overlapping mid-run and Stop hooks queue two distinct items"
SLOW="$TDIR/slowbin"; mkdir -p "$SLOW"
cat > "$SLOW/say" <<'EOF'
#!/bin/bash
out=""
while [ $# -gt 0 ]; do
  [ "$1" = "-o" ] && { out="$2"; shift; }
  shift
done
cat > /dev/null
sleep 2
[ -n "$out" ] && printf 'FAKEAUDIO' > "$out"
EOF
chmod +x "$SLOW/say"
R11="$TDIR/root11"
printf 'all' > "$THOME/.claude/speak-when"
printf '{"transcript_path":"%s","session_id":"%s","cwd":"%s","hook_event_name":"PostToolUse","tool_name":"Bash"}' \
  "$T7" "$SID_FULL" "$PROJ" \
  | env HOME="$THOME" PATH="$SLOW:$STUB:$PATH" SPEAKYSPEAK_SPEECH_ROOT="$R11" bash "$HOOK" &
MID_PID=$!
sleep 0.1
printf '{"transcript_path":"%s","session_id":"%s","cwd":"%s"}' "$T7" "$SID_FULL" "$PROJ" \
  | env HOME="$THOME" PATH="$SLOW:$STUB:$PATH" SPEAKYSPEAK_SPEECH_ROOT="$R11" bash "$HOOK"
wait "$MID_PID"
rm -f "$THOME/.claude/speak-when"
N11=$(ls "$R11/queue/"*.json 2>/dev/null | wc -l | tr -d " ")
if [ "$N11" = "2" ]; then ok "two items survived the overlap"
else bad "expected 2 queued items, got $N11 — an id collision ate a reply"; fi
DUP11=0
for j in "$R11/queue/"*.json; do
  case $(jq -r .text "$j" 2>/dev/null | untime) in
    "THE FINAL ANSWER.") : ;;
    *"THE FINAL ANSWER"*) DUP11=1 ;;   # Stop re-gathered the mid-run text too
  esac
done
[ "$DUP11" = 0 ] && ok "Stop spoke only the remainder (fresh .seen re-read)" \
  || bad "Stop re-spoke the mid-run text — stale .seen snapshot"

# --- test 11b: two Stops for one reply ---------------------------------------
# Both used to read .seen before either had written it: the reply was read twice (2026-12-25).
echo "test 11b: two Stops at once for the same reply read it once"
for lam in "" "The only answer."; do
  R11b="$TDIR/root11b-${lam:+lam}"; T11b="$TDIR/t11b.jsonl"
  { e_user u1 "do the thing"; e_text a1 "The only answer."; } > "$T11b"
  for k in 1 2 3; do
    jq -n --arg t "$T11b" --arg s "$SID_FULL" --arg c "$PROJ" --arg m "$lam" '{transcript_path:$t,session_id:$s,cwd:$c,hook_event_name:"Stop"} + (if $m == "" then {} else {last_assistant_message:$m} end)' \
      | env HOME="$THOME" PATH="$STUB:$PATH" SPEAKYSPEAK_SPEECH_ROOT="$R11b" bash "$HOOK" & done; wait
  N11b=$(ls "$R11b/queue/"*.json 2>/dev/null | wc -l | tr -d " ")
  [ "$N11b" = 1 ] && ok "queued once ($([ -n "$lam" ] && echo with || echo without) the reply's text handed over)" || bad "queued $N11b times"
done

# --- test 12: a failed render does not permanently consume the reply --------
echo "test 12: after a say failure, the next Stop can still speak the reply"
FAILBIN="$TDIR/failbin"; mkdir -p "$FAILBIN"
printf '#!/bin/bash\ncat > /dev/null\nexit 1\n' > "$FAILBIN/say"
chmod +x "$FAILBIN/say"
R12="$TDIR/root12"; T12="$TDIR/t12.jsonl"
{ e_user u1 "do the thing"
  e_text a1 "The important answer."
} > "$T12"
printf '{"transcript_path":"%s","session_id":"%s","cwd":"%s"}' "$T12" "$SID_FULL" "$PROJ" \
  | env HOME="$THOME" PATH="$FAILBIN:$STUB:$PATH" SPEAKYSPEAK_SPEECH_ROOT="$R12" bash "$HOOK"
if ls "$R12/queue/"*.m4a >/dev/null 2>&1; then bad "queued audio from a failing renderer"
else ok "failed render queued nothing"; fi
run_hook "$T12" "$R12"
if [ "$(qtext "$R12")" = "The important answer." ]; then ok "reply recovered on the next Stop"
else bad "reply lost for good: .seen was not rolled back on failure"; fi

# --- test 13: a reply that is entirely a code block queues nothing ----------
# Real `say` renders empty stdin into a valid silent m4a, so this used to
# queue a playable empty row. .seen must still advance: an unspeakable reply
# is skipped by decision, and without the mark every later Stop would re-poll it.
echo "test 13: code-block-only reply is skipped, marked seen, no phantom item"
R13="$TDIR/root13"; T13="$TDIR/t13.jsonl"
{ e_user u1 "do the thing"
  e_text a1 '```\nrm -rf build && make\n```'
} > "$T13"
run_hook "$T13" "$R13"
if ls "$R13/queue/"*.m4a >/dev/null 2>&1; then bad "phantom silent item queued"
else ok "nothing queued"; fi
grep -q "nothing speakable after cleaning" "$R13/hook.log" 2>/dev/null \
  && ok "hook logged the deliberate skip" || bad "expected 'nothing speakable' in hook.log"
[ "$(cat "$R13/.seen-$SID" 2>/dev/null)" = "a1" ] \
  && ok ".seen advanced past the skipped reply" || bad ".seen not advanced — later Stops will re-poll this reply"

# --- test 13b: a block handed over to paste is spoken; a command is not ----
echo "test 13b: prose in a PASTE THIS block is spoken, a pasted command is not"
R13b="$TDIR/root13b"; T13b="$TDIR/t13b.jsonl"
{ e_user u1 "do the thing"
  e_text a1 'For the main session:\n\n===== PASTE THIS =====\n```\nGo. Build it in your own copy.\nThen tell me.\n```\n===== END PASTE =====\n\nAnd to put them back:\n\n===== PASTE THIS =====\n```\nmv /tmp/a/* /tmp/b/\n```\n===== END PASTE =====\n\nDone.'
} > "$T13b"
run_hook "$T13b" "$R13b"
Q13b=$(qtext "$R13b" | untime | tr "\n" " " | sed -E "s/ +/ /g")
case $Q13b in
  *"Paste this: Go. Build it in your own copy. Then tell me."*) ok "the paste block was spoken after \"Paste this:\"" ;;
  *) bad "paste block not spoken: $Q13b" ;;
esac
case $Q13b in
  *mv*|*PASTE*|*=====*) bad "a marker or the pasted command was spoken: $Q13b" ;;
  *) ok "markers and the pasted command stayed silent" ;;
esac

# --- test 14: a permission prompt is chimed and spoken, never .seen-marked --
# Notification hooks carry no transcript text; the prompt must queue as a
# normal item whose text names the session and repeats Claude Code's message,
# and must leave .seen alone (it is not a reply). Any other notification_type
# stays silent, and the chime plays even when the deck would not.
echo "test 14: Notification permission_prompt is spoken with a chime, other types stay silent"
R14="$TDIR/root14"
run_notify() {  # $1 = notification_type, $2 = speech root
  printf '{"session_id":"%s","cwd":"%s","session_title":"finance sweep","hook_event_name":"Notification","notification_type":"%s","title":"Permission needed","message":"Claude needs your permission to use Bash"}' \
    "$SID_FULL" "$PROJ" "$1" \
    | env HOME="$THOME" PATH="$STUB:$PATH" SPEAKYSPEAK_SPEECH_ROOT="$2" bash "$HOOK"
}
run_notify permission_prompt "$R14"
if [ "$(qtext "$R14")" = "Waiting on you in finance sweep. Claude needs your permission to use Bash" ]; then ok "prompt queued with session name + message"
else bad "prompt text wrong: '$(qtext "$R14")'"; fi
[ -e "$R14/.seen-$SID" ] && bad ".seen written by a prompt" || ok ".seen untouched"
R14b="$TDIR/root14b"
run_notify auth_success "$R14b"
if ls "$R14b/queue/"*.m4a >/dev/null 2>&1; then bad "auth_success notification was spoken"
else ok "unrelated notification type stays silent"; fi

# --- test 15: a Dock-launched Claude Code's bare PATH still speaks ----------
# The desktop app / VS Code / Cursor hand hooks launchd's PATH, not the login
# shell's: no Homebrew dir. The hook must reach jq and finish the queue
# contract with only the system dirs (plus the stubs standing in for say/open/
# afplay). A regression here reads as "installed fine, total silence".
echo "test 15: the Stop hook completes under a bare Dock-style PATH"
R15="$TDIR/root15"; fresh_t2
printf '{"transcript_path":"%s","session_id":"%s","cwd":"%s"}' "$T2" "$SID_FULL" "$PROJ" \
  | env HOME="$THOME" PATH="$STUB:/usr/bin:/bin:/usr/sbin:/sbin" SPEAKYSPEAK_SPEECH_ROOT="$R15" bash "$HOOK"
if ls "$R15/queue/"*.json >/dev/null 2>&1; then ok "queued with PATH=$STUB:/usr/bin:/bin:/usr/sbin:/sbin"
else bad "nothing queued under a bare PATH (hook.log: $(cat "$R15/hook.log" 2>/dev/null | tail -2 | tr '\n' ' '))"; fi

# A headless job (launchd `claude -p`) exports SPEAKYSPEAK_QUIET=1; the same
# transcript that queues in test 2 must queue nothing and log nothing.
echo "test 16: SPEAKYSPEAK_QUIET=1 silences the run"
R16="$TDIR/root16"; fresh_t2
printf '{"transcript_path":"%s","session_id":"%s","cwd":"%s"}' "$T2" "$SID_FULL" "$PROJ" \
  | env HOME="$THOME" PATH="$STUB:$PATH" SPEAKYSPEAK_SPEECH_ROOT="$R16" SPEAKYSPEAK_QUIET=1 bash "$HOOK"
if ls "$R16/queue/"*.json >/dev/null 2>&1; then bad "queued despite SPEAKYSPEAK_QUIET=1"
else ok "nothing queued"; fi
[ -e "$R16/hook.log" ] && bad "hook.log written; the quiet exit should cost nothing" || ok "no hook.log written"

# ~/.claude/speak-name-first = every track opens with the session name (the
# folder name when the session has no title), spoken and stored in `text`.
echo "test 17: speak-name-first puts the session name at the front of the text"
R17="$TDIR/root17"; touch "$THOME/.claude/speak-name-first"; fresh_t2
run_hook "$T2" "$R17"
rm -f "$THOME/.claude/speak-name-first"
want="$(basename "$PROJ" | tr '_-' '  ')."
got=$(cat "$R17/queue/"*.json 2>/dev/null | jq -r '.text' | head -1 | cut -c1-${#want})
[ "$got" = "$want" ] && ok "text opens with '$want'" || bad "text opens with '$got', wanted '$want'"
R17b="$TDIR/root17b"; fresh_t2; run_hook "$T2" "$R17b"
got=$(cat "$R17b/queue/"*.json 2>/dev/null | jq -r '.text' | head -1 | cut -c1-${#want})
[ "$got" != "$want" ] && ok "without the knob the name is not added" || bad "name added without the knob"

# --- test 18: GNU coreutils first on PATH still speaks ----------------------
# Plenty of developers put Homebrew's gnubin ahead of /usr/bin, and there
# `date -j`, `date -r <epoch>` and `stat -f %m` fail. The fast-flush age check
# then read every reply as ancient and dropped it as "no fresh text" (14 of 31
# tests failed under gnubin, 2026-09-25). These stubs fail the BSD-only forms
# the way GNU does; the hook must not reach them.
echo "test 18: GNU date/stat ahead of the system ones on PATH"
GNU="$TDIR/gnubin"; mkdir -p "$GNU"
cat > "$GNU/date" <<'EOF2'
#!/bin/bash
for a in "$@"; do case $a in -j|-r) echo "date: GNU stand-in refuses $a" >&2; exit 1 ;; esac; done
exec /bin/date "$@"
EOF2
cat > "$GNU/stat" <<'EOF2'
#!/bin/bash
echo "stat: GNU stand-in: cannot read file system information for '%m'" >&2; exit 1
EOF2
chmod +x "$GNU/date" "$GNU/stat"
R18="$TDIR/root18"; fresh_t2
printf '{"transcript_path":"%s","session_id":"%s","cwd":"%s"}' "$T2" "$SID_FULL" "$PROJ" \
  | env HOME="$THOME" PATH="$STUB:$GNU:$PATH" SPEAKYSPEAK_SPEECH_ROOT="$R18" bash "$HOOK"
J18=$(ls "$R18/queue/"*.json 2>/dev/null | head -1)
if [ -n "$J18" ]; then ok "queued with GNU date/stat first on PATH"
else bad "nothing queued under GNU date/stat (hook.log: $(tail -1 "$R18/hook.log" 2>/dev/null))"; fi
[ -n "$J18" ] && jq -r .text "$J18" | grep -Eq '^\[[0-9]+:[0-9][0-9] [ap]m\] ' \
  && ok "reply time still stamped" || bad "reply time missing: '$(jq -r .text "$J18" 2>/dev/null | head -1 | cut -c1-20)'"
[ -n "$J18" ] && ! jq -r .preview "$J18" | grep -Eq '^\[[0-9]+:[0-9][0-9] [ap]m\]' \
  && ok "preview carries no time (the row shows it)" || bad "preview stamped: '$(jq -r .preview "$J18" 2>/dev/null | head -1 | cut -c1-20)'"

# --- test 19: a non-ASCII folder name survives a Dock launch (no LANG) ------
echo "test 19: project names keep accents, spaces and non-Latin scripts without LANG"
for name in "café app" "プロジェクト"; do
  P19="$TDIR/$name"; mkdir -p "$P19"; R19="$TDIR/root19-$RANDOM"; fresh_t2
  printf '{"transcript_path":"%s","session_id":"%s","cwd":"%s"}' "$T2" "$SID_FULL" "$P19" \
    | env -u LANG -u LC_ALL -u LC_CTYPE HOME="$THOME" PATH="$STUB:$PATH" SPEAKYSPEAK_SPEECH_ROOT="$R19" bash "$HOOK"
  got=$(jq -r .project "$R19/queue/"*.json 2>/dev/null)
  [ "$got" = "$name" ] && ok "project '$name' kept" || bad "project '$name' became '$got'"
done

# --- test 20: a moved app is found by bundle id, never played twice ---------
# `open -a ~/Applications/...` fails when the user moved the app; the afplay
# fallback then played the reply while the moved deck played it as well.
echo "test 20: open by bundle id when the app is not in ~/Applications"
MV="$TDIR/movedbin"; mkdir -p "$MV"
printf '#!/bin/bash\necho "open $*" >> "%s/calls20"\ncase "$*" in *" -a "*) exit 1 ;; esac\nexit 0\n' "$TDIR" > "$MV/open"
printf '#!/bin/bash\necho "afplay $*" >> "%s/calls20"\n' "$TDIR" > "$MV/afplay"
chmod +x "$MV/open" "$MV/afplay"
R20="$TDIR/root20"; fresh_t2
printf '{"transcript_path":"%s","session_id":"%s","cwd":"%s"}' "$T2" "$SID_FULL" "$PROJ" \
  | env HOME="$THOME" PATH="$MV:$STUB:$PATH" SPEAKYSPEAK_SPEECH_ROOT="$R20" bash "$HOOK"
grep -q 'open -g -b com.adamraabe.SpeakySpeak' "$TDIR/calls20" 2>/dev/null && ok "fell back to the bundle id" || bad "no bundle-id open: $(cat "$TDIR/calls20" 2>/dev/null)"
grep -q '^afplay .*\.m4a' "$TDIR/calls20" 2>/dev/null && bad "afplay played it too (two voices)" || ok "no afplay double play"

# --- test 20a: sound off in the app: no chime, no afplay fallback -------------
echo "test 20a: speak-sound-off silences the chime and the fallback"
SO="$TDIR/sobin"; mkdir -p "$SO"
printf '#!/bin/bash\nexit 1\n' > "$SO/open"
printf '#!/bin/bash\necho "afplay $*" >> "%s/calls20a"\n' "$TDIR" > "$SO/afplay"; chmod +x "$SO/open" "$SO/afplay"
for off in no yes; do
  rm -f "$TDIR/calls20a"; [ $off = yes ] && touch "$THOME/.claude/speak-sound-off"
  R20A="$TDIR/root20a-$off"; fresh_t2
  printf '{"hook_event_name":"Notification","notification_type":"permission_prompt","message":"May I?","transcript_path":"%s","session_id":"%s","cwd":"%s"}' "$T2" "$SID_FULL" "$PROJ" \
    | env HOME="$THOME" PATH="$SO:$STUB:$PATH" SPEAKYSPEAK_SPEECH_ROOT="$R20A" bash "$HOOK"
  sleep 0.5
  if [ $off = no ]; then grep -q Hero "$TDIR/calls20a" 2>/dev/null && ok "chimes with sound on" || bad "no chime with sound on"
  else [ -e "$TDIR/calls20a" ] && bad "played: $(cat "$TDIR/calls20a")" || ok "silent with sound off"
       ls "$R20A/queue/"*.json >/dev/null 2>&1 && ok "still queued to read" || bad "nothing queued"; fi
done
rm -f "$THOME/.claude/speak-sound-off"

# --- test 20b: a running app is left alone (F-0012) --------------------------
# `open` tells a running app to show its window again, so a closed player came
# back with every reply.
echo "test 20b: no open while the app is running"
printf '#!/bin/bash\necho "ASN:0x0-0x1-\\"SpeakySpeak\\":"\n' > "$MV/lsappinfo"; chmod +x "$MV/lsappinfo"
rm -f "$TDIR/calls20"; R20B="$TDIR/root20b"; fresh_t2
printf '{"transcript_path":"%s","session_id":"%s","cwd":"%s"}' "$T2" "$SID_FULL" "$PROJ" \
  | env HOME="$THOME" PATH="$MV:$STUB:$PATH" SPEAKYSPEAK_SPEECH_ROOT="$R20B" bash "$HOOK"
ls "$R20B/queue/"*.json >/dev/null 2>&1 && ok "still queued" || bad "nothing queued"
[ -e "$TDIR/calls20" ] && bad "called: $(cat "$TDIR/calls20")" || ok "no open, no afplay"

# --- test 21: tables, relative paths and ASCII arrows read cleanly ----------
echo "test 21: table rules dropped, relative file paths shortened, -> read as 'to'"
R21="$TDIR/root21"; T21="$TDIR/t21.jsonl"
{ e_user u1 "go"
  e_text a1 '| File | Change |\n|---|:---:|\n| auth.py | retry |\n\nEdited src/components/Button.tsx and hooks/speak-reply.sh; old -> new.'
} > "$T21"
run_hook "$T21" "$R21"
got=$(qtext "$R21")
case $got in *"---"*) bad "table rule spoken: $got" ;; *) ok "table rule dropped" ;; esac
case $got in *"Edited Button.tsx and speak-reply.sh"*) ok "relative paths shortened" ;; *) bad "paths: $got" ;; esac
case $got in *"old to new"*) ok "-> read as to" ;; *) bad "arrow: $got" ;; esac

# --- test 22: scripted runs are quiet unless speak-headless says otherwise ---
echo "test 22: claude -p / Agent SDK runs stay silent; interactive surfaces speak"
T22="$TDIR/t22.jsonl"   # fresh timestamps: the fast-flush gate only takes entries under 120s old
{ e_user u1 "do the thing"; e_text a1 "Scripted or not, this is the reply."; } > "$T22"
for ep in sdk-cli sdk-ts sdk-py cli claude-desktop claude-vscode local-agent; do
  R22="$TDIR/root22-$ep"
  printf '{"transcript_path":"%s","session_id":"%s","cwd":"%s","hook_event_name":"Stop"}' "$T22" "$SID_FULL" "$PROJ" \
    | env HOME="$THOME" PATH="$STUB:$PATH" SPEAKYSPEAK_SPEECH_ROOT="$R22" CLAUDE_CODE_ENTRYPOINT="$ep" bash "$HOOK"
  q=no; ls "$R22/queue/"*.json >/dev/null 2>&1 && q=yes
  case $ep in
    sdk-*) [ "$q" = no ] && grep -q "scripted run ($ep) not read aloud" "$R22/hook.log" 2>/dev/null \
             && ok "$ep quiet, and hook.log says why" || bad "$ep: queued=$q log=$(cat "$R22/hook.log" 2>/dev/null)" ;;
    *)     [ "$q" = yes ] && ok "$ep spoken" || bad "$ep went silent" ;;
  esac
done
touch "$THOME/.claude/speak-headless"
R22b="$TDIR/root22b"
printf '{"transcript_path":"%s","session_id":"%s","cwd":"%s","hook_event_name":"Stop"}' "$T22" "$SID_FULL" "$PROJ" \
  | env HOME="$THOME" PATH="$STUB:$PATH" SPEAKYSPEAK_SPEECH_ROOT="$R22b" CLAUDE_CODE_ENTRYPOINT=sdk-cli bash "$HOOK"
rm -f "$THOME/.claude/speak-headless"
ls "$R22b/queue/"*.json >/dev/null 2>&1 && ok "speak-headless brings sdk-cli back" || bad "speak-headless ignored"
R22c="$TDIR/root22c"
printf '{"transcript_path":"%s","session_id":"%s","cwd":"%s","hook_event_name":"PostToolUse"}' "$T5" "$SID_FULL" "$PROJ" \
  | env HOME="$THOME" PATH="$STUB:$PATH" SPEAKYSPEAK_SPEECH_ROOT="$R22c" CLAUDE_CODE_ENTRYPOINT=sdk-cli bash "$HOOK"
[ -e "$R22c/hook.log" ] && bad "a quieted tool call wrote to hook.log" || ok "quieted tool calls leave no trace"

# Quit means quit (2026-11-10): the app's Quit command leaves
# ~/.claude/speak-quit. While it exists the hook must not reopen the app
# (open), queue anything, or fall back to afplay; without it, the same
# transcript queues and opens the app as before.
echo "test 23: speak-quit keeps a quit app quit"
SPY="$TDIR/spybin"; mkdir -p "$SPY"
for t in open afplay; do
  printf '#!/bin/bash\necho "%s $*" >> "%s/calls"\nexit 0\n' "$t" "$SPY" > "$SPY/$t"; chmod +x "$SPY/$t"
done
R23="$TDIR/root23"; touch "$THOME/.claude/speak-quit"
printf '{"transcript_path":"%s","session_id":"%s","cwd":"%s","hook_event_name":"Stop"}' "$T2" "$SID_FULL" "$PROJ" \
  | env HOME="$THOME" PATH="$SPY:$STUB:$PATH" SPEAKYSPEAK_SPEECH_ROOT="$R23" bash "$HOOK"
rm -f "$THOME/.claude/speak-quit"
[ -s "$SPY/calls" ] && bad "quit app was touched: $(tr '\n' ' ' < "$SPY/calls")" || ok "no open, no afplay while quit"
ls "$R23/queue/"*.json >/dev/null 2>&1 && bad "queued while quit" || ok "nothing queued while quit"
R23b="$TDIR/root23b"
printf '{"transcript_path":"%s","session_id":"%s","cwd":"%s","hook_event_name":"Stop"}' "$T2" "$SID_FULL" "$PROJ" \
  | env HOME="$THOME" PATH="$SPY:$STUB:$PATH" SPEAKYSPEAK_SPEECH_ROOT="$R23b" bash "$HOOK"
grep -q '^open ' "$SPY/calls" 2>/dev/null && ok "without the marker the app is opened again" || bad "no open call without the marker"
ls "$R23b/queue/"*.json >/dev/null 2>&1 && ok "without the marker the reply queues" || bad "nothing queued without the marker"

# SpeakySpeak Next takes replies by itself (28 Dec): ~/.claude/speak-next names it and says where
# it is. Then a reply is made with the older app quit or gone, Next is the one opened, and the
# older app stays closed; without that file, or with Next off the Mac, all is as above.
echo "test 23b: with SpeakySpeak Next on the job, the older app isn't needed"
NXT="$TDIR/Apps/SpeakySpeak Next.app"; OLD="$THOME/Applications/SpeakySpeak.app"; mkdir -p "$NXT" "$OLD"
stop_next() { # speech root: a Stop, and what was opened
  rm -f "$SPY/calls"
  printf '{"transcript_path":"%s","session_id":"%s","cwd":"%s","hook_event_name":"Stop"}' "$T2" "$SID_FULL" "$PROJ" \
    | env HOME="$THOME" PATH="$SPY:$STUB:$PATH" SPEAKYSPEAK_SPEECH_ROOT="$1" bash "$HOOK"
  grep -h '^open ' "$SPY/calls" 2>/dev/null | tr '\n' ' '
}
queued() { ls "$1/queue/"*.json >/dev/null 2>&1; }
printf 'com.adamraabe.SpeakySpeak.trial.mac\n%s\n' "$NXT" > "$THOME/.claude/speak-next"
touch "$THOME/.claude/speak-quit"
C=$(stop_next "$TDIR/r23c"); [ "$C" = "open -g -a $NXT " ] && queued "$TDIR/r23c" && ok "older app quit: the reply is made and Next alone is opened" || bad "older app quit: opened '$C'"
rm -f "$THOME/.claude/speak-quit"
C=$(stop_next "$TDIR/r23d"); [ "$C" = "open -g -a $OLD " ] && queued "$TDIR/r23d" && ok "both there: the older app is opened, as before" || bad "both there: opened '$C'"
rm -rf "$OLD"
C=$(stop_next "$TDIR/r23e"); [ "$C" = "open -g -a $NXT " ] && queued "$TDIR/r23e" && ok "older app gone from the Mac: Next is opened" || bad "older app gone: opened '$C'"
printf '#!/bin/bash\n[[ "$*" = *trial.mac ]] && echo ASN:0x0-0x1:\nexit 0\n' > "$SPY/lsappinfo"; chmod +x "$SPY/lsappinfo"
C=$(stop_next "$TDIR/r23f"); [ -z "$C" ] && queued "$TDIR/r23f" && ok "Next runs already: it is left alone" || bad "Next runs already, and still opened '$C'"
rm -f "$SPY/lsappinfo"; touch "$THOME/.claude/speak-quit"; mv "$NXT" "$TDIR/away.app"
C=$(stop_next "$TDIR/r23g"); [ -z "$C" ] && ! queued "$TDIR/r23g" && ok "Next taken off the Mac and the older app quit: quiet" || bad "both away: opened '$C'"
mv "$TDIR/away.app" "$NXT"; rm -f "$THOME/.claude/speak-next"
C=$(stop_next "$TDIR/r23h"); [ -z "$C" ] && ! queued "$TDIR/r23h" && ok "both quit: quiet" || bad "both quit: opened '$C'"
rm -f "$THOME/.claude/speak-quit"
[ -e "$SPY/calls" ] && grep -q afplay "$SPY/calls" && bad "the hook played one itself" || ok "and the hook plays nothing itself"

# --- test 24: last_assistant_message (Stop hook field, 2026-11-21) ----------
# Claude Code hands Stop the final reply's text. The gate then accepts only the
# entry carrying that text, stays silent when it is the .seen one (Stop also
# fires on /clear and /compact), and speaks the field alone when the
# transcript never shows it. Gather still reads the transcript.
run_lam() {  # $1 = transcript, $2 = speech root, $3 = last_assistant_message
  jq -n --arg t "$1" --arg s "$SID_FULL" --arg c "$PROJ" --arg m "$3" \
    '{transcript_path: $t, session_id: $s, cwd: $c, hook_event_name: "Stop", last_assistant_message: $m}' \
    | env HOME="$THOME" PATH="${SOON:+$SOONBIN:}$STUB:$PATH" SPEAKYSPEAK_SPEECH_ROOT="$2" bash "$HOOK"
}
echo "test 24a: with the field, an already-flushed turn still gathers every entry"
R24a="$TDIR/root24a"; run_lam "$T2" "$R24a" "Second part."
[ "$(qtext "$R24a")" = $'First part.\n\nSecond part.' ] && ok "gathered both entries" || bad "text is '$(qtext "$R24a")'"
[ "$(cat "$R24a/.seen-$SID" 2>/dev/null)" = a3 ] && ok ".seen marks the final entry" || bad ".seen is '$(cat "$R24a/.seen-$SID" 2>/dev/null)'"

echo "test 24b: with the field, a reply that flushes late is waited for, then gathered"
R24b="$TDIR/root24b"; T24b="$TDIR/t24b.jsonl"
{ e_user u1 "do the thing"; e_text a1 "First part."; e_tooluse a2 "Checking one thing."; e_toolresult u2; } > "$T24b"
( sleep 2; e_text a3 "Second part." >> "$T24b" ) &
run_lam "$T24b" "$R24b" "Second part."
wait
[ "$(qtext "$R24b")" = $'First part.\n\nChecking one thing.\n\nSecond part.' ] && ok "waited for the late entry and gathered the turn" || bad "text is '$(qtext "$R24b")'"

echo "test 24c: with the field, a reply already in .seen stays silent at once (/clear, /compact)"
R24c="$TDIR/root24c"; mkdir -p "$R24c"; printf 'a3' > "$R24c/.seen-$SID"
s0=$(date +%s); run_lam "$T2" "$R24c" "Second part."; s1=$(date +%s)
ls "$R24c/queue/"*.json >/dev/null 2>&1 && bad "re-spoke the seen reply" || ok "stayed silent"
[ $((s1 - s0)) -lt 10 ] && ok "without waiting out the poll window" || bad "took $((s1 - s0)) s"

echo "test 24d: with the field, a transcript that never shows the reply speaks the field alone"
R24d="$TDIR/root24d"; T24d="$TDIR/t24d.jsonl"
{ e_user u1 "do the thing"; e_tooluse a1 "Quick check on X before answering."; } > "$T24d"
SOON=1 run_lam "$T24d" "$R24d" "The final answer is ready."
[ "$(qtext "$R24d")" = "The final answer is ready." ] && ok "spoke the field, not the preamble" || bad "text is '$(qtext "$R24d")'"
grep -q "speaking last_assistant_message" "$R24d/hook.log" 2>/dev/null && ok "logged the fallback" || bad "no fallback line in hook.log"

echo "test 24e: with the field, a reply with the same words as the last one is still spoken"
R24e="$TDIR/root24e"; T24e="$TDIR/t24e.jsonl"; mkdir -p "$R24e"; printf 'a1' > "$R24e/.seen-$SID"
{ e_user u1 "do the thing"; e_text a1 "Done."; e_user u2 "and the other"; } > "$T24e"
( sleep 1.5; e_text a2 "Done." >> "$T24e" ) &
run_lam "$T24e" "$R24e" "Done."
wait
[ "$(qtext "$R24e")" = "Done." ] && ok "spoke the second Done." || bad "text is '$(qtext "$R24e")'"
[ "$(cat "$R24e/.seen-$SID" 2>/dev/null)" = a2 ] && ok ".seen marks the new entry" || bad ".seen is '$(cat "$R24e/.seen-$SID" 2>/dev/null)'"

# --- tests 24f to 24i: a reply with something newer already below it ---------
# The next message is sent just as Claude finishes, and that turn writes an entry before the hook
# looks. The reply was then never the last entry, and it was dropped for good (22 Dec).
e_old() { printf '{"type":"assistant","uuid":"%s","timestamp":"%s","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$1" "$(/bin/date -u -v-1H +%Y-%m-%dT%H:%M:%S.000Z)" "$2"; }
echo "test 24f: a reply the next turn has already written below is still read, whole and at once"
R24f="$TDIR/root24f"; T24f="$TDIR/t24f.jsonl"; mkdir -p "$R24f"; printf 'a0' > "$R24f/.seen-$SID"
passed() { e_text a0 "Before."; e_user u1 "do the thing"; e_text a1 "First part."; e_tooluse a2 ""; e_toolresult r1
           e_text a3 "The reply."; e_user u2 "next"; e_tooluse a4 "On it."; }
passed > "$T24f"; run_lam "$T24f" "$R24f" "The reply."
[ "$(qtext "$R24f")" = $'First part.\n\nThe reply.' ] && ok "both parts of the turn, nothing of the next" || bad "text is '$(qtext "$R24f")'"
[ "$(cat "$R24f/.seen-$SID")" = a3 ] && ok ".seen marks it" || bad ".seen is '$(cat "$R24f/.seen-$SID")'"
grep -q "further up (a3)" "$R24f/hook.log" && ok "logged as found further up" || bad "hook.log: $(cat "$R24f/hook.log")"

echo "test 24g: a next turn already read aloud is not marked unread, nor read again"
# this sleep stands in for the next turn's own hook: at the first wait it has spoken a5
R24g="$TDIR/root24g"; T24g="$TDIR/t24g.jsonl"; mkdir -p "$R24g" "$TDIR/slp"; printf 'a0' > "$R24g/.seen-$SID"
printf '#!/bin/bash\nprintf a5 > "%s"\nexec /bin/sleep "$@"\n' "$R24g/.seen-$SID" > "$TDIR/slp/sleep"; chmod +x "$TDIR/slp/sleep"
{ passed; e_toolresult r2; e_text a5 "Next one."; } > "$T24g"
( PATH="$TDIR/slp:$PATH"; run_lam "$T24g" "$R24g" "The reply." )
[ "$(qtext "$R24g")" = $'First part.\n\nThe reply.' ] && ok "the reply is read" || bad "text is '$(qtext "$R24g")'"
[ "$(cat "$R24g/.seen-$SID")" = a5 ] && ok ".seen stays on the later one" || bad ".seen is '$(cat "$R24g/.seen-$SID")'"

echo "test 24h: the same words further up are never taken for a reply that has not landed"
# an hour-old "Done." nobody read, and a "Done." said before a tool call in this very turn
R24h="$TDIR/root24h"; T24h="$TDIR/t24h.jsonl"
{ e_user u1 "one"; e_old a1 "Done."; e_user u2 "two"; e_text a2 "Done."; e_tooluse a3 ""; e_toolresult r1
  e_text a4 "Now the rest."; e_tooluse a5 ""; e_toolresult r2; } > "$T24h"
( sleep 4; e_text a6 "Done." >> "$T24h" ) &
run_lam "$T24h" "$R24h" "Done."
wait
[ "$(qtext "$R24h")" = $'Done.\n\nNow the rest.\n\nDone.' ] && ok "waited for the real one and read the whole turn" || bad "text is '$(qtext "$R24h")'"

echo "test 24i: a message typed between the gate and the gather does not cut the reply short"
R24i="$TDIR/root24i"; T24i="$TDIR/t24i.jsonl"
{ e_user u1 "do the thing"; e_text a1 "First part."; e_tooluse a2 ""; e_toolresult r1; e_text a3 "The reply."; e_user u2 "next"; } > "$T24i"
run_lam "$T24i" "$R24i" "The reply."
[ "$(qtext "$R24i")" = $'First part.\n\nThe reply.' ] && ok "both parts are read" || bad "text is '$(qtext "$R24i")'"

# --- test 25: the link is this session's own (12/19) ------------------------
# A side session that reads the git log has the main session's link in its
# transcript, later than its own; the Claude button then opened the wrong one.
echo "test 25: the Claude button's link is the session's own, never one it read"
OWN=https://claude.ai/code/session_01OwnOwnOwnOwn; MAIN=https://claude.ai/code/session_01MainMainMain
t25() {  # $1 = file, $2 = the session id on its own bridge entry ("" for no entry)
  { [ -n "$2" ] && printf '{"type":"system","subtype":"bridge_status","sessionId":"%s","url":"%s","content":"on"}\n' "$2" "$OWN"
    e_user u1 "what changed?"; e_tooluse a1 ""
    printf '{"type":"user","uuid":"u2","message":{"content":[{"type":"tool_result","content":"Claude-Session: %s"}]},"toolUseResult":{"stdout":"{\\"type\\":\\"system\\",\\"subtype\\":\\"bridge_status\\",\\"url\\":\\"%s\\"}"}}\n' "$MAIN" "$MAIN"
    e_text a2 "Two commits."; } > "$1"
}
qlink() { jq -r '.link // "none"' "$1/queue/"*.json 2>/dev/null | head -1; }
t25 "$TDIR/t25a.jsonl" "$SID_FULL"; run_hook "$TDIR/t25a.jsonl" "$TDIR/root25a"
[ "$(qlink "$TDIR/root25a")" = "$OWN" ] && ok "its own link, not the one in the git log" || bad "link is '$(qlink "$TDIR/root25a")'"
t25 "$TDIR/t25b.jsonl" ""; run_hook "$TDIR/t25b.jsonl" "$TDIR/root25b"
[ "$(qlink "$TDIR/root25b")" = none ] && ok "no link of its own: none, not another session's" || bad "link is '$(qlink "$TDIR/root25b")'"
t25 "$TDIR/t25c.jsonl" "the-session-it-was-forked-from"; mkdir -p "$THOME/.claude/sessions"
printf '{"sessionId":"%s","bridgeSessionId":"session_01LiveLiveLive","updatedAt":2}' "$SID_FULL" > "$THOME/.claude/sessions/1.json"
printf '{"sessionId":"another","bridgeSessionId":"session_01MainMainMain","updatedAt":3}' > "$THOME/.claude/sessions/2.json"
run_hook "$TDIR/t25c.jsonl" "$TDIR/root25c"; rm -r "$THOME/.claude/sessions"
[ "$(qlink "$TDIR/root25c")" = https://claude.ai/code/session_01LiveLiveLive ] && ok "the live session file comes first" || bad "link is '$(qlink "$TDIR/root25c")'"

echo
echo "hook tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
