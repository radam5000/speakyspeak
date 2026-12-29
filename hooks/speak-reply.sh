#!/bin/bash
# Stop hook: render Claude's final reply to audio and enqueue it for
# SpeakySpeak (~/Applications/SpeakySpeak.app), which plays items one at
# a time — no overlapping sessions. Play order is the app's business
# (flat or grouped by session); this script only produces queue items.
# SPEAKYSPEAK_SPEECH_ROOT exists for the fixture tests in tests/ (isolated
# queue, no interference with a live deck watching /tmp/claude-speech).
# Production never sets it; the app hard-codes /tmp/claude-speech.
# Claude Code launched from the Dock (desktop app, VS Code, Cursor) hands hooks
# a bare PATH without Homebrew, and macOS 14 has no /usr/bin/jq, so a bare
# `jq` call there died silently with an empty hook.log. System paths first so
# the built-in jq on 15+ wins; Homebrew's Apple Silicon and Intel dirs after.
PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
# Many developers put GNU coreutils first on PATH (Homebrew's gnubin), where
# `date -j`, `date -r <epoch>` and `stat -f %m` mean something else or fail.
# Under gnubin the fast-flush age check read every reply as ancient, so most
# replies were dropped as "no fresh text" (14 of 31 hook tests failed,
# 2026-09-25). The BSD tools are called by absolute path for that reason.
# The locale is pinned for the same kind of reason: a Dock-launched Claude
# Code has no LANG, so tr and ${#var} worked in bytes and a folder named
# "café-app" became "caf-app" (a Japanese name became empty), and a German
# locale printed no am/pm for the reply time.
export LC_ALL=en_US.UTF-8
# The queue holds every reply's full text in /tmp, and /tmp is shared by every
# account on the Mac: owner-only files, so another login cannot read them.
umask 077
SPEECH_ROOT="${SPEAKYSPEAK_SPEECH_ROOT:-/tmp/claude-speech}"
LOG=$SPEECH_ROOT/hook.log
QUEUE=$SPEECH_ROOT/queue
RENDER=$SPEECH_ROOT/render           # warm TTS daemon's request queue
ALIVE="$RENDER/daemon.alive"         # daemon heartbeat; hook only uses it when fresh
APP="$HOME/Applications/SpeakySpeak.app"
# Since 12/11 on Adam's Mac this path is the rebuilt app (bundle id
# com.adamraabe.SpeakySpeak.next.mac), which takes the replies and sends each to
# iCloud for the phone (Adam: "make the new Mac app send replies to iCloud itself,
# so I can remove the old app", then "name the old version 'old' and the new one
# simply speakyspeak"); the frozen app is "SpeakySpeak Old.app" and is never woken.
NEWID=com.adamraabe.SpeakySpeak.next.mac
[ -f "$HOME/.claude/speak-off" ] && exit 0
# Quit means quit (Adam, 2026-11-10). The app's Quit command leaves this file
# and the app deletes it when it is opened again. Without this check the
# `open -g -a` further down relaunched the app on the very next reply, so Quit
# never stuck. Exit before rendering: no reopen, no queue, no afplay fallback.
# SpeakySpeak Next works without this app since 28 Dec (Adam: "make speaky work w/o older app").
# While it is there to take in replies, ~/.claude/speak-next names it: its bundle id, then where it
# is. Next's own Quit removes that file. So a reply is made as long as either app is there for it,
# and an app that was quit stays closed. Read without starting a program: this runs at every tool call.
NEXT=""; NEXTAPP=""
[ -f "$HOME/.claude/speak-next" ] && { read -r NEXT; read -r NEXTAPP; } < "$HOME/.claude/speak-next"
[ -n "$NEXTAPP" ] && [ -d "$NEXTAPP" ] || NEXT=""
QUIT=""; [ -f "$HOME/.claude/speak-quit" ] && QUIT=1
[ -n "$QUIT" ] && [ -z "$NEXT" ] && exit 0
# Per-process silence for headless runs: launchd/cron jobs that run `claude -p`
# export SPEAKYSPEAK_QUIET=1 so their working narration never reaches the deck
# (Adam, 2026-09-12: the 5:00 sweep and the 7:30/7:45/8:00 loops were all
# being read aloud in "every line" mode). speak-off is the global switch; this
# one is inherited only by the job that set it. No log line: it must cost nothing.
[ -n "${SPEAKYSPEAK_QUIET:-}" ] && exit 0
# Scripted runs are quiet by default for everyone (2026-09-25). Claude Code
# marks them itself: `claude -p` runs with CLAUDE_CODE_ENTRYPOINT=sdk-cli, and
# Agent SDK programs with sdk-ts or sdk-py. Interactive surfaces are cli,
# claude-desktop, claude-vscode, local-agent, so they are untouched. Without
# this, anyone's commit-message script or cron job was read aloud; only jobs
# that knew to set SPEAKYSPEAK_QUIET were silent. An app that drives
# `claude -p` as its chat window is the one case that wants these read:
# ~/.claude/speak-headless (Settings ▸ Speech) turns them back on.
HEADLESS=""
case ${CLAUDE_CODE_ENTRYPOINT:-} in
  sdk-*) [ -f "$HOME/.claude/speak-headless" ] || HEADLESS=$CLAUDE_CODE_ENTRYPOINT ;;
esac
# no speak-rate file = the voice's natural pace, so the deck's 1× is true 1×
RATE=$(cat "$HOME/.claude/speak-rate" 2>/dev/null || echo "")
VOICE=$(cat "$HOME/.claude/speak-voice" 2>/dev/null || echo "")
RATEARGS=()
[ -n "$RATE" ] && RATEARGS=(-r "$RATE")

# No speak-voice file: probe for the best installed voice instead of
# hard-coding one — `say -v` with a voice this Mac never downloaded fails
# outright, which read as "installed fine, total silence" on a fresh machine.
# No match at all = no -v flag = the system default voice, which always works.
pick_say_voice() {
  local voices v
  voices=$(say -v '?' 2>/dev/null)
  for v in "Ava (Premium)" "Ava (Enhanced)" "Zoe (Premium)" "Samantha (Enhanced)" "Samantha"; do
    if printf '%s\n' "$voices" | grep -qF "$v"; then printf '%s' "$v"; return; fi
  done
}
VOICEARGS=()
say_voiceargs() {
  [ -n "$VOICE" ] || VOICE=$(pick_say_voice)
  [ -n "$VOICE" ] && VOICEARGS=(-v "$VOICE")
}

# Engine: Kokoro-82M (local neural TTS via mlx-audio, uv tool) when installed,
# else macOS say. Override with ~/.claude/speak-engine = "say" | "kokoro".
# speak-rate/speak-voice are say-only; Kokoro renders at natural pace and the
# deck's playback speed control handles pacing.
KOKORO_BIN="$HOME/.local/bin/mlx_audio.tts.generate"
KOKORO_MODEL="mlx-community/Kokoro-82M-bf16"
KOKORO_VOICE=$(cat "$HOME/.claude/speak-voice-kokoro" 2>/dev/null || echo "bf_lily")
ENGINE=$(cat "$HOME/.claude/speak-engine" 2>/dev/null || echo "")
if [ -z "$ENGINE" ]; then
  if [ -x "$KOKORO_BIN" ]; then ENGINE=kokoro; else ENGINE=say; fi
fi

# Released on exit by the EXIT traps in this script. There is only ever ONE
# active trap; every `trap` call in this file must route through cleanup_all
# (the afplay fallback replaces the trap and does), or a lock leaks.
MIDLOCK=""
CLAIMDIR=""
cleanup_midlock() { [ -n "$MIDLOCK" ] && rmdir "$MIDLOCK" 2>/dev/null; return 0; }
cleanup_all() {
  [ -n "$CLAIMDIR" ] && rmdir "$CLAIMDIR" 2>/dev/null
  cleanup_midlock
  return 0
}

input=$(cat)

# WHEN to speak. Two entry points share this script and everything below it:
#
#   Stop         - the turn is over and Claude is waiting for the user. The
#                  only behaviour that existed until 2026-08-22.
#   PostToolUse  - fires mid-turn, after each tool call, so a long agentic run
#                  is narrated as it happens instead of going silent for twenty
#                  minutes. (Adam, 2026-08-22: a 20-minute everething debug run
#                  in which three "press the power button now" instructions were
#                  never spoken, because the turn simply never ended.)
#
# ~/.claude/speak-when picks the mode; absent file = "end" = the old behaviour:
#   end          - Stop only.
#   substantial  - Stop + mid-run entries of at least $MINWORDS words, so the
#                  short connective lines ("Let me check that.") stay quiet.
#   all          - Stop + every mid-run entry.
# ~/.claude/speak-min-words overrides the 15-word threshold (no GUI; a tuning
# escape hatch, deliberately not a second control in the Settings window).
#
# Checked here, before any other work, because in "end" mode this script is
# spawned after every single tool call and must cost as close to nothing as
# it can.
event=$(printf '%s' "$input" | jq -r '.hook_event_name // "Stop"')
# One log line per quieted run (at its Stop), so "why is it silent" has an
# answer in hook.log; the per-tool-call events exit without a trace.
if [ -n "$HEADLESS" ]; then
  if [ "$event" = Stop ]; then
    mkdir -p "$SPEECH_ROOT"
    echo "$(date) $(printf '%s' "$input" | jq -r '.session_id // "?"' | cut -c1-8) scripted run ($HEADLESS) not read aloud; touch ~/.claude/speak-headless to hear these" >> "$LOG"
  fi
  exit 0
fi

# Third entry point (2026-09-03, Adam: "I'm getting a lot of permission
# questions in various sessions and don't even hear a chime"):
#
#   Notification - Claude Code is WAITING ON THE USER: a permission prompt
#                  (yes/no on a tool call), an elicitation dialog, an agent
#                  that needs input. Nothing in the transcript announces it,
#                  so a session parked behind another window just sits there.
#
# Play a chime distinct from the end-of-reply one at once (the render below
# takes a second), then queue the question as a normal item so the deck
# says which session wants what. No .seen bookkeeping: this text is not in
# the transcript, and every prompt should be spoken even if it repeats.
# speak-when is not consulted; a prompt is never "mid-run noise".
# Chime: ~/.claude/speak-prompt-chime holds a path; absent = Hero.aiff
# (the Stop chime is Glass.aiff, wired separately in settings.json).
kind=reply
if [ "$event" = "Notification" ]; then
  ntype=$(printf '%s' "$input" | jq -r '.notification_type // empty')
  case $ntype in permission_prompt|elicitation_dialog|agent_needs_input) ;; *) exit 0 ;; esac
  kind=notify
  CHIME=$(cat "$HOME/.claude/speak-prompt-chime" 2>/dev/null || echo "")
  [ -n "$CHIME" ] || CHIME=/System/Library/Sounds/Hero.aiff
  # sound off in the app (it keeps this file): no chime either
  [ -f "$CHIME" ] && [ ! -f "$HOME/.claude/speak-sound-off" ] && { afplay "$CHIME" >/dev/null 2>&1 & }
fi
WHEN=$(cat "$HOME/.claude/speak-when" 2>/dev/null | tr -d '[:space:]')
[ -n "$WHEN" ] || WHEN=end
case $WHEN in end|substantial|all) ;; *) WHEN=end ;; esac
[ "$kind" = reply ] && [ "$event" != "Stop" ] && [ "$WHEN" = end ] && exit 0
MINWORDS=$(cat "$HOME/.claude/speak-min-words" 2>/dev/null | tr -cd '0-9')
[ -n "$MINWORDS" ] || MINWORDS=15
[ "$WHEN" = all ] && MINWORDS=0

t=$(printf '%s' "$input" | jq -r '.transcript_path // empty')
[ "$kind" = notify ] || [ -f "$t" ] || exit 0
full_sid=$(printf '%s' "$input" | jq -r '.session_id // "session"')
sid=$(printf '%s' "$full_sid" | cut -c1-8)

# Opt-in: turns another Claude session started are not read aloud (Adam, 2026-12-13:
# "Every time you send something to another session, it winds up playing on
# Speaky Speak ... too many replies coming at me"). The turn is everything
# after the last turn-end marker (Claude Code's turn_duration and
# stop_hook_summary entries; trailing ones are dropped, since this hook runs
# async and the current turn's own marker may already be written). Quiet only
# when that turn holds a cross-session message (origin.kind "peer") or a
# cross-session idle notice AND no message Adam typed: a typed message, even
# one queued mid-turn, means the turn is spoken as before. No marker found, or
# anything unclear, means speak. Checked 2026-12-13 against every turn end in
# 60 transcripts: 403 typed turns all spoken, 138 peer and idle turns quiet.
# Notification prompts (a permission question) still speak: they wait on Adam.
peer_turn() {
  jq -rs '
    def mark: .type == "system" and (.subtype == "turn_duration" or .subtype == "stop_hook_summary");
    def queued: .type == "attachment" and .attachment.type == "queued_command";
    def human: (queued and (.attachment.origin.kind // "") == "human") or .type == "user"
      and ((.isCompactSummary // false) | not)
      and (((.origin.kind // "") == "human")
           or (((.isMeta // false) | not)
               and ((.origin.kind // "human") == "human")
               and ((.message.content | type) == "string"
                    or ([.message.content[]? | select(.type == "tool_result")] | length) == 0)));
    def peer: (queued and (.attachment.origin.kind // "") == "peer") or .type == "user" and (.isMeta // false)
      and (((.origin.kind // "") == "peer")
           or ((.message.content | type) == "string"
               and (.message.content | startswith("[Cross-session idle notice]"))));
    [.[] | select(((.isSidechain // false) | not)
                  and (.type == "user" or .type == "assistant" or queued or mark))]
    | until(length == 0 or (last | mark | not); .[0:-1])
    | ((map(mark) | rindex(true)) // -1) as $m
    | (if $m < 0 then null else .[$m+1:] end) as $w
    | if $w == null then ""
      elif ($w | any(human)) then ""
      elif ($w | any((.origin.kind // .attachment.origin.kind // "") == "peer")) then "a message from another session"
      elif ($w | any(peer)) then "another session going idle"
      else "" end
  ' "$t" 2>/dev/null
}
# Off unless ~/.claude/speak-skip-peers exists (an opt-in for now: Adam, 12/13,
# unsure it is right for every user).
if [ "$kind" = reply ] && [ -f "$HOME/.claude/speak-skip-peers" ]; then
  why_quiet=$(peer_turn)
  if [ -n "$why_quiet" ]; then
    if [ "$event" = Stop ]; then
      mkdir -p "$SPEECH_ROOT"
      echo "$(date) $sid turn started by $why_quiet, not read aloud" >> "$LOG"
    fi
    exit 0
  fi
fi
# perl, not tr: GNU tr (gnubin) is byte-based even in a UTF-8 locale and cut
# "café" to "caf" plus half a character
proj=$(basename "$(printf '%s' "$input" | jq -r '.cwd // "project"')" | perl -CSD -pe 's/[^\p{L}\p{N} ._-]//g')
[ -n "$proj" ] || proj=project

# Item label: the session's title (set via /rename or --name), best source
# first — hook input, then the Remote Control bridge files. Falls back to
# the project folder name.
title=$(printf '%s' "$input" | jq -r '.session_title // empty')
if [ -z "$title" ]; then
  title=$(jq -rs --arg sid "$full_sid" \
    '[.[] | select(.sessionId == $sid and (.name // "") != "")] | sort_by(.updatedAt) | last | .name // empty' \
    "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"/sessions/*.json 2>/dev/null)
fi
{ [ -z "$title" ] || [ "$title" = "null" ]; } && title="$proj"

mkdir -p "$QUEUE"
find "$SPEECH_ROOT" \( -name '*.m4a' -o -name '*.json' -o -name '*.end' -o -name '*.done' -o -name '.seen-*' -o -name '.took-*' -o -name '.claim-*' \) -mtime +2 -delete 2>/dev/null

# Returns "<uuid>\t<timestamp>\t<text>" — but ONLY when the last assistant
# entry in the file is a text entry. Mid-turn preambles ("Quick check on X
# before answering.") are always followed by tool_use entries, so they can
# never qualify; while the turn's final reply hasn't flushed yet the last
# entry is a tool_use/thinking entry and this returns "", which keeps the
# poll loop below waiting. Sidechain (subagent) entries are excluded so a
# background agent finishing after Stop isn't spoken as the reply.
# NOTE: the array filter below is load-bearing for the GATE. If a transcript
# format ever carries assistant text as a plain string, that entry becomes
# invisible here and an OLDER entry reads as "last" — a gate-widening failure.
# Censused 2026-08-25: 100% of assistant entries are arrays today.
extract() {
  jq -rs '
    [.[] | select(.type == "assistant" and ((.isSidechain // false) | not)
                  and (.message.content | type) == "array")]
    | last
    | if . == null then ""
      elif ([.message.content[] | select(.type == "tool_use")] | length) > 0 then ""
      else ([.message.content[] | select(.type == "text") | .text] | join("\n")) as $t
        | if $t == "" then ""
          else (.uuid // "x") + "\t" + (.timestamp // "x") + "\t" + $t end
      end
  ' "$t" 2>/dev/null
}

# extract() decides WHEN to speak; this decides WHAT. A turn's prose is usually
# split across several assistant text entries with tool_use entries between them
# — a long answer, an Artifact publish, a closing paragraph. Speaking only the
# last entry meant everything before the tool call went unread. So once extract()
# has settled, collect every text entry back to whichever boundary comes first
# walking backwards:
#
#   1. the last real user message — a non-meta user entry not carrying a
#      tool_result; tool_results, meta injections, and the system/frame-link/mode
#      bookkeeping entries must never be read as a turn boundary; or
#   2. the entry already spoken last time (the uuid in .seen-<sid>).
#
# Boundary 2 is what makes this safe. A turn can resume with no real user message
# in between — a cross-session message, a background task finishing, any meta
# injection — and boundary 1 alone then walks back through turns that were
# already read aloud. Observed 2026-08-12 in three sessions: finance re-spoke
# 6.4k chars of the previous reply, and one session re-spoke a reply from 14
# hours earlier, which is untraceable to anything on screen. Boundary 2 can't be
# fooled by a transcript shape nobody has seen yet: anything at or before the
# seen uuid was spoken, full stop. The seen entry itself is excluded, same as the
# real-user entry is.
#
# Thinking blocks are excluded, and each entry's own text blocks join with "\n"
# exactly as extract() does, so the tail of this always equals extract()'s body
# (the check below relies on it). It starts at the entry the gate settled on: anything
# below that belongs to the next turn. A message sent right after the reply landed
# used to be taken as the boundary, and only the reply's last part was read (22 Dec).
gather_turn() {
  jq -rs --arg seen "$last_seen" --arg upto "$uuid" '
    def realuser: .type == "user"
      and ((.isMeta // false) | not)
      and ((.origin.kind // "human") != "task-notification")
      and ((.message.content | type) == "string"
           or ([.message.content[]? | select(.type == "tool_result")] | length) == 0);
    [.[] | select(((.isSidechain // false) | not)
                  and (.type == "user" or .type == "assistant"))]
    | (map(.uuid == $upto) | rindex(true)) as $e
    | (if $e == null then . else .[0:$e+1] end)
    | reverse
    | (map(realuser) | index(true)) as $u
    | (if $seen == "" then null else (map(.uuid == $seen) | index(true)) end) as $s
    | ([$u, $s] | map(select(. != null)) | min) as $i
    | (if $i == null then . else .[0:$i] end)
    | reverse
    | [.[] | select(.type == "assistant")
           | ([.message.content[]? | select(.type == "text") | .text] | join("\n"))]
    | map(select(test("\\S")))
    | join("\n\n")
  ' "$t" 2>/dev/null
}

# Mid-turn counterpart to gather_turn(). Same two boundaries walking backwards
# (last real user message / last spoken uuid), plus ONE extra guard that
# gather_turn does not need:
#
#   only text entries that are ALREADY FOLLOWED BY A TOOL CALL are eligible.
#
# That guard is the whole safety of this path. A turn's real final reply is by
# definition the text that comes after the last tool call, and this hook runs
# async - the final reply can land in the transcript while we are still
# rendering. Without the guard we could mark that reply as spoken, and Stop
# would then skip it: the actual answer would never be read aloud. With it,
# the newest thing this path can ever touch is a mid-turn preamble.
#
# Returns "<uuid>\t<text>". The uuid is the newest ELIGIBLE entry whether or
# not the word filter kept it, so filler that was deliberately skipped is not
# offered again at Stop - "skip" means skip, not "read it later".
gather_midturn() {
  jq -rs --arg seen "$last_seen" --argjson minw "$MINWORDS" '
    def realuser: .type == "user"
      and ((.isMeta // false) | not)
      and ((.origin.kind // "human") != "task-notification")
      and ((.message.content | type) == "string"
           or ([.message.content[]? | select(.type == "tool_result")] | length) == 0);
    def istool: ((.message.content | type) == "array")
      and (((.type == "assistant")
            and ([.message.content[] | select(.type == "tool_use")] | length) > 0)
        or ((.type == "user")
            and ([.message.content[] | select(.type == "tool_result")] | length) > 0));
    [.[] | select(((.isSidechain // false) | not)
                  and (.type == "user" or .type == "assistant"))]
    | reverse
    | (map(realuser) | index(true)) as $u
    | (if $seen == "" then null else (map(.uuid == $seen) | index(true)) end) as $s
    | ([$u, $s] | map(select(. != null)) | min) as $i
    | (if $i == null then . else .[0:$i] end)
    # still newest-first here: drop everything newer than the last tool call
    | (map(istool) | index(true)) as $k
    | (if $k == null then [] else .[$k:] end)
    | reverse
    | [.[] | select(.type == "assistant" and (.message.content | type) == "array")
           | { uuid: (.uuid // ""),
               text: ([.message.content[] | select(.type == "text") | .text] | join("\n")) }]
    | map(select(.text | test("\\S")))
    | if length == 0 then "" else
        (last.uuid) as $mark
        | ( map(select((.text | [splits("[ \t\n]+")]
                              | map(select(length > 0)) | length) >= $minw))
            | map(.text) | join("\n\n") ) as $body
        | if ($body | test("\\S")) then $mark + "\t" + $body else "" end
      end
  ' "$t" 2>/dev/null
}

# Stop fires a beat BEFORE the turn's final text entry hits the transcript
# file (observed: hook grabbed the previous reply at 20:42:17 while the real
# one flushed at 20:42:17.073). So the last text in the file at hook start is
# usually the PREVIOUS turn's reply. Accept an entry only if it
#   (a) appeared after the hook started (definitely this turn's reply), or
#   (b) was already there but is unspoken (uuid != .seen) AND fresh (<120s) —
#       the fast-flush case.
# Stale backlog can never qualify; if nothing fresh lands in 30s, stay silent.
SEEN="$SPEECH_ROOT/.seen-$sid"
last_seen=$(cat "$SEEN" 2>/dev/null || echo "")
# One Stop per reply (2026-12-25). Two Stops for the same reply in the same second (the hook wired
# twice, or Claude Code calling it twice) both read .seen before either wrote it, and the reply was
# read twice: every time in a test, once for real on 12/22. mkdir lets only the first through; it is
# given back where .seen is, when the voice could not be made.
took=""
take() { mkdir "$SPEECH_ROOT/.took-$sid-$1" 2>/dev/null && { took="$SPEECH_ROOT/.took-$sid-$1"; return 0; }
  echo "--- $(date) $sid another Stop has this reply already ($1), silent" >> "$LOG"; return 1; }
give_back() { [ -z "$took" ] || rmdir "$took" 2>/dev/null; return 0; }
# Mid-turn (PostToolUse). Sets $text and falls through to the render pipeline,
# or exits. The Stop gate below is deliberately not consulted: at PostToolUse
# time the newest entry is a tool_use, so extract() would return "" every time.
uuid=""
if [ "$kind" = notify ]; then
  # "Waiting on you in <session>. <what Claude Code said>." The session name
  # comes first because that is the thing the listener has to go find; the
  # message is capped so a prompt quoting a long command stays a sentence.
  nmsg=$(printf '%s' "$input" | jq -r '.message // empty' | tr '\n' ' ' | sed -E 's/[[:space:]]+/ /g; s/^ +//; s/ +$//')
  [ ${#nmsg} -gt 240 ] && nmsg="${nmsg:0:240}"
  [ -n "$nmsg" ] || nmsg="Claude Code needs an answer from you."
  text="Waiting on you in $title. $nmsg"
  echo "$(date) $sid prompt type=$ntype chars=${#text}" >> "$LOG"
fi

if [ "$kind" = reply ] && [ "$event" != "Stop" ]; then
  # Parallel tool calls ("Ran 3 shell commands") fire this hook several times
  # at once. Without a mutex each copy reads the same .seen and queues the same
  # words two or three times. Whoever loses the race just exits - nothing is
  # lost, because .seen only advances when text is actually spoken, so the next
  # winner picks up everything that accumulated.
  MIDLOCK="$SPEECH_ROOT/.mid-$sid.lock"
  if [ -d "$MIDLOCK" ]; then
    lmt=$(/usr/bin/stat -f %m "$MIDLOCK" 2>/dev/null || echo 0)
    [ $(( $(date +%s) - lmt )) -gt 600 ] && rmdir "$MIDLOCK" 2>/dev/null
  fi
  mkdir "$MIDLOCK" 2>/dev/null || exit 0
  trap cleanup_all EXIT
  out=$(gather_midturn)
  [ -n "$out" ] || exit 0
  uuid=${out%%$'\t'*}
  body=${out#*$'\t'}
  { [ -z "$body" ] || [ "$body" = "$out" ]; } && exit 0
  text=$body
  printf '%s' "$uuid" > "$SEEN"
  echo "$(date) $sid midturn mode=$WHEN minw=$MINWORDS chars=${#text}" >> "$LOG"
fi

if [ "$kind" = reply ] && [ "$event" = "Stop" ]; then
# last_assistant_message (2026-11-21): Claude Code now hands the Stop hook the
# final reply's text, and its hooks docs say read-aloud hooks should use it
# because the transcript may not hold the final message yet at Stop time. It
# sharpens the gate without replacing it:
#   - when present, the gate accepts ONLY the entry whose text is that reply
#     (or ends it), so the start_uuid/120-second freshness guess and the 0.5 s
#     preamble re-check are not needed: a preamble can never match;
#   - if that entry is already the .seen one, the reply was spoken before
#     (Stop also fires on /clear, /compact, /resume) and the hook stays silent;
#   - if the transcript never shows it within the poll window, the field alone
#     is spoken, where the hook used to give up silently. No .seen is written
#     then (there is no uuid); the next real user message is the boundary.
# Absent (older Claude Code), everything below runs exactly as before.
# gather_turn still reads the transcript: the field only holds the final text.
lam=$(printf '%s' "$input" | jq -r '.last_assistant_message // empty' 2>/dev/null)
norm() { printf '%s' "$1" | perl -CSD -0777 -pe 's/\s+/ /g; s/^ //; s/ $//'; }
lam_n=""; [ -n "$lam" ] && lam_n=$(norm "$lam")
[ -n "$lam_n" ] || lam=""
lam_matches() {  # $1 = entry body: is it the final reply (all of it, or its tail)?
  local b; b=$(norm "$1")
  [ -n "$b" ] && case $lam_n in *"$b") return 0 ;; esac
  return 1
}
# The reply when something newer already stands below it: the next message was sent just as Claude
# finished, and that turn wrote an entry before this hook looked. extract() then never shows the
# reply, and until 27 Dec the hook waited 30 s, took it for an old one and stayed silent. In a long
# session one look takes seconds, so a message sent 3 to 11 s after the reply was enough (twice on
# 26 Dec: the reply was only read with the next one, once 17 minutes late).
# This does not widen the gate. It takes only an entry
#   - whose WHOLE text is last_assistant_message, with no tool call in it (a tail is not enough),
#   - whose turn is over: a typed message or Claude Code's own end-of-turn mark stands below it, so
#     a preamble with the same words is never taken for a reply that has not landed yet,
#   - after the last one spoken, and written no longer than two minutes before this Stop (the same
#     bound as further down), so an old "Done." is never taken for the new one.
# "<uuid>\t<true: .seen is already past it, leave it>\t<text>"
stop_at=$(date +%s)
passed_reply() {
  jq -rs --arg l "$lam_n" --arg seen "$last_seen" --arg now "$(cat "$SEEN" 2>/dev/null)" --argjson since $((stop_at - 120)) '
    def norm: gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "");
    def has($k): (.message.content | type) == "array" and ([.message.content[] | select(.type == $k)] | length) > 0;
    def txt: [.message.content[] | select(.type == "text") | .text] | join("\n");
    def over: (.type == "system" and (.subtype == "turn_duration" or .subtype == "stop_hook_summary"))
      or (.type == "user" and ((.isMeta // false) | not) and ((.origin.kind // "human") != "task-notification")
          and (has("tool_result") | not));
    [.[] | select((.isSidechain // false) | not)] | to_entries
    | def at(f): (map(select(.value | f) | .key) | last) // -1;
      at(.uuid == $seen) as $s | at(.uuid == $now) as $n | at(over) as $o
    | map(select(.key > $s and .key < $o and .key != $n and .value.type == "assistant")
          | select((.value | has("text") and (has("tool_use") | not)) and (.value | txt | norm) == $l)
          | select((.value.timestamp // "" | sub("\\.[0-9]+Z$"; "Z") | (try fromdateiso8601 catch 0)) >= $since))
    | last
    | if . == null then "" else (.value.uuid // "x") + "\t\($n > .key)\t" + (.value | txt) end
  ' "$t" 2>/dev/null
}
# where the transcript stood when Stop fired; the field makes it unnecessary (one whole read less)
start_out=""; [ -n "$lam" ] || start_out=$(extract)
start_uuid=${start_out%%$'\t'*}
text=""
for n in $(seq 1 60); do
  out=$(extract)
  uuid=${out%%$'\t'*}
  rest=${out#*$'\t'}
  ts=${rest%%$'\t'*}
  body=${rest#*$'\t'}
  if [ -n "$lam" ] && [ -n "$body" ] && [ "$body" != "null" ]; then
    if lam_matches "$body"; then
      if [ "$uuid" = "$last_seen" ]; then
        # The same words twice in a row ("Done." after "Done."): the transcript
        # may still be showing the last turn's entry, so give the new one 3 s
        # to land before taking this for a Stop with nothing new to say.
        seen_hits=$((${seen_hits:-0} + 1))
        [ "$seen_hits" -le 6 ] && { sleep 0.5; continue; }
        echo "--- $(date) $sid last_assistant_message is the reply already spoken ($uuid), silent" >> "$LOG"
        exit 0
      fi
      take "$uuid" || exit 0
      last_seen=$(cat "$SEEN" 2>/dev/null || echo "")   # same re-read as below
      text=$body
      printf '%s' "$uuid" > "$SEEN"
      echo "$(date) $sid gate: matched last_assistant_message ($uuid)" >> "$LOG"
      break
    fi
  fi
  if [ -n "$lam" ]; then
    # the last entry is not the reply (yet): from the second look on, see whether it stands further
    # up, then keep waiting
    if [ $((n % 4)) = 2 ] && out=$(passed_reply) && [ -n "$out" ]; then
      uuid=${out%%$'\t'*}; rest=${out#*$'\t'}
      take "$uuid" || exit 0
      text=${rest#*$'\t'}
      # .seen as it is now, for the same reason as above, unless it already points to a later turn
      [ "${rest%%$'\t'*}" = true ] || { last_seen=$(cat "$SEEN" 2>/dev/null || echo ""); printf '%s' "$uuid" > "$SEEN"; }
      echo "$(date) $sid gate: matched last_assistant_message further up ($uuid), a newer entry is below it" >> "$LOG"
      break
    fi
    sleep 0.5; continue
  fi
  if [ -n "$body" ] && [ "$body" != "null" ] && [ "$uuid" != "$last_seen" ]; then
    ok=0
    if [ "$uuid" != "$start_uuid" ]; then
      ok=1   # appeared after Stop fired
    else
      entry_epoch=$(/bin/date -j -u -f "%Y-%m-%dT%H:%M:%S" "${ts%%.*}" +%s 2>/dev/null || echo 0)
      age=$(( $(date +%s) - entry_epoch ))
      [ "$age" -le 120 ] && ok=1
    fi
    if [ "$ok" = 1 ]; then
      # a text entry flushes a beat before its sibling tool_use entry
      # (observed ~300ms gap), so "last entry is text" can be a preamble
      # caught mid-flush — accept only if still last after a beat
      sleep 0.5
      [ "$(extract)" != "$out" ] && continue
      # re-read .seen NOW: it was snapshotted before a poll loop that can run
      # 30s, and a mid-turn hook may have spoken (and marked) text in that
      # window — gathering against the stale snapshot re-spoke it (2026-08-25
      # audit, reproduced). Must happen BEFORE the overwrite on the next line,
      # or the boundary would become this entry's own uuid and gather nothing.
      take "$uuid" || exit 0
      last_seen=$(cat "$SEEN" 2>/dev/null || echo "")
      text=$body
      printf '%s' "$uuid" > "$SEEN"
      break
    fi
  fi
  sleep 0.5
done
lam_only=0
if [ -z "$text" ] && [ -n "$lam" ]; then
  # Never flushed in 30 s. Speak the field alone, unless the reply IS in the
  # transcript somewhere (an older, already-handled entry): then stay silent.
  seen_before=$(jq -rs --arg l "$lam_n" '
      def norm: gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "");
      [.[] | select(.type == "assistant" and ((.isSidechain // false) | not)
                    and (.message.content | type) == "array")
           | [.message.content[] | select(.type == "text") | .text] | join("\n") | norm
           | select(. != "" and . == $l)]
      | length > 0' "$t" 2>/dev/null)
  if [ "$seen_before" = true ]; then
    echo "--- $(date) $sid last_assistant_message matches an older entry, silent" >> "$LOG"
  else
    text=$lam; lam_only=1
    echo "--- $(date) $sid transcript never showed the reply, speaking last_assistant_message (chars=${#lam})" >> "$LOG"
  fi
fi
if [ -z "$text" ]; then
  echo "--- $(date) $sid no fresh text after polling (start: $start_uuid, seen: $last_seen)" >> "$LOG"
  exit 0
fi

# Widen from the settled entry to the whole turn — but only if the gathered text
# still ENDS with that entry. If it doesn't, the transcript moved under us or the
# shape is unexpected, and the settled entry alone stays the safe answer. (The
# quoted expansion in a case pattern matches literally, so markdown in $text
# can't act as a glob.) Skipped when only the field was available: there is
# no settled entry to gather back from.
if [ "$lam_only" = 0 ]; then
full=$(gather_turn)
case $full in
  *"$text") text=$full ;;
  *) echo "--- $(date) $sid gather_turn tail mismatch, speaking last entry only" >> "$LOG" ;;
esac
fi
fi

# Turn the raw reply into something pleasant to LISTEN to (not read): drop
# fenced code blocks, then in one Unicode-aware perl pass rewrite the bits that
# read terribly aloud, then strip leftover markdown punctuation. perl -CSD so
# emoji match by codepoint. Order matters: links/slash-commands/paths resolve
# before the blanket symbol strip removes their delimiters, and arrows become
# "to" before \p{Extended_Pictographic} would otherwise delete the emoji ones.
#   [text](url) -> text   ·   bare url -> "link"
#   /code-review -> "code review"   ·   ~/a/b/c.swift -> "c.swift"
#   src/app/page.tsx -> "page.tsx"   ·   |---|---| table rules and --- lines -> dropped
#   → -> "to"   ·   -> => -> "to"   ·   ✅🚀⏰™ℹ㊙ any emoji + skin-tone/ZWJ/keycap joiners -> removed
# \p{Extended_Pictographic} covers every pictographic emoji (incl. future ones)
# without touching digits/#/*; the second pass mops up flags, modifiers,
# variation selectors, keycap joiners, and bullet/geometric-shape glyphs.
#
# One kind of fenced block IS spoken: the text Claude hands over to paste
# (Adam's rule: "===== PASTE THIS =====" on the line above the fence, "=====
# END PASTE =====" below). Prose in it is spoken after "Paste this:"; a
# command (no line ends in . ! ? or :) is dropped like any other code (Adam,
# 12/6: "fix ... such that paste responses like this are spoken aloud").
clean=$(printf '%s' "$text" \
  | awk '
      /^[[:space:]]*=+[[:space:]]*PASTE THIS[[:space:]]*=+[[:space:]]*$/ && !infence { keep = 1; next }
      /^[[:space:]]*=+[[:space:]]*END PASTE[[:space:]]*=+[[:space:]]*$/ && !infence { keep = 0; next }
      /^[[:space:]]*```/ {
        if (infence) {
          infence = 0
          if (speak && prose) { print "Paste this:"; printf "%s", buf }
          buf = ""; next
        }
        infence = 1; speak = keep; keep = 0; prose = 0; buf = ""; next
      }
      infence { if (speak) { buf = buf $0 "\n"; if ($0 ~ /[.!?:][)"\047]?[[:space:]]*$/) prose = 1 }; next }
      NF { keep = 0 }
      { print }
    ' \
  | perl -CSD -pe '
      s/\[([^\]]+)\]\([^)]*\)/$1/g;
      s{https?://\S+}{link}g;
      s{(^|[\s(\[\x60"'\''])/([A-Za-z][\w-]*)(?![\w/])}{$1 . ($2 =~ tr/-/ /r)}ge;
      s{(^|[\s(\[\x60"'\''])((?:~|\.{1,2})?(?:/[\w.\-]+){2,}/?)}{ $1 . (grep { length } split m{/}, $2)[-1] }ge;
      $_ = "\n" if /^[ \t|:\-]*-{3,}[ \t|:\-]*$/;
      s{(^|[\s(\[\x60"'\''])(?:[\w.\-]+/){2,}([\w.\-]*[\w\-]\.[A-Za-z][A-Za-z0-9]{0,5})(?![\w/])}{$1$2}g;
      s{(^|[\s(\[\x60"'\''])[a-z0-9_.][\w.\-]*/([\w.\-]*[\w\-]\.[A-Za-z][A-Za-z0-9]{0,5})(?![\w/])}{$1$2}g;
      s/[ \t]*(?<!-)(?:->|=>)[ \t]*/ to /g;
      s/[\x{2190}-\x{21FF}\x{27A1}\x{2B05}-\x{2B07}]/ to /g;
      s/\p{Extended_Pictographic}//g;
      s/[\x{1F1E6}-\x{1F1FF}\x{1F3FB}-\x{1F3FF}\x{FE00}-\x{FE0F}\x{200D}\x{20E3}\x{2022}\x{25A0}-\x{25FF}]//g;
    ' \
  | sed -E 's/[*_`#>|]+/ /g' \
  | sed -E 's/^[[:space:]]*[-+][[:space:]]+/ /' \
  | sed -E 's/[[:space:]]+/ /g; s/ +([.,;:!?])/\1/g; s/^ +//; s/ +$//')

# A reply that was entirely fenced code cleans down to nothing; real `say`
# happily renders empty stdin into a 28-byte silent m4a, which queued a
# playable empty row (reproduced 2026-08-25). .seen stays advanced: skipping
# an unspeakable reply is a decision, not a failure.
case $clean in
  *[![:space:]]*) ;;
  *) echo "--- $(date) $sid nothing speakable after cleaning" >> "$LOG"; exit 0 ;;
esac

# one-line preview for the deck's list (project + opening words); truncation
# happens codepoint-aware in the jq below — BSD `cut -c` counts bytes and
# split multi-byte characters into a trailing U+FFFD
preview=$(printf '%s' "$clean" | tr '\n' ' ' | sed -E 's/[[:space:]]+/ /g; s/^ +//')

# The id doubles as the filename, and `date +%s` only has 1-second
# resolution, so two replies from ONE session inside the same second used to
# write the same path and the first was silently overwritten — a reply the
# user never heard, with no error anywhere. That is not hypothetical: the
# mid-run PostToolUse speak followed by the Stop speak lands about a second
# apart, which made tests/run-hook-tests.sh test 8 fail ~50% of the time
# (diagnosed 2026-08-23). Walking the stamp forward keeps the documented
# <epoch>-<sid> queue contract intact and keeps ids monotonic; `created`
# moves with it, which is what the deck should show anyway.
# The probe alone is a TOCTOU: while a render is in flight the files are still
# named .tmp-*, so a second hook in the same second saw an empty slot and both
# wrote the same final path (reproduced 2026-08-25: a PostToolUse and a Stop
# 0.05s apart destroyed the mid-turn reply, both logging success on one id).
# mkdir is the atomic claim; the EXIT trap and the 2-day sweep free it.
stamp=$(date +%s)
while [ -e "$QUEUE/${stamp}-${sid}.json" ] || [ -e "$QUEUE/${stamp}-${sid}.m4a" ] \
   || ! mkdir "$QUEUE/.claim-${stamp}-${sid}" 2>/dev/null; do
  stamp=$((stamp + 1))
done
id="${stamp}-${sid}"
CLAIMDIR="$QUEUE/.claim-$id"
trap cleanup_all EXIT

# Reply time on the deck row AND in the spoken text, derived from `created`
# (2026-09-03, Adam). This replaces the global "open every substantial reply
# with [H:MM am]" rule: CC 2.1.246 prints the finish time on the terminal's
# duration line, so the reply text no longer carries one, and the deck lost
# its "[10:50 am] TL..." label. Skipped when the text already opens with a
# stamp (sessions started before the rule was retired).
# Since 1.2.32 only the spoken text carries it: the row already shows the time,
# at its right with the length (Adam, 12/4: "the time is written here, and then
# the time is written there again, which is very confusing"). The apps strip a
# stamp from older previews.
tstamp=$(/bin/date -r "$stamp" "+%-I:%M %p" | tr 'A-Z' 'a-z')
case $clean in
  \[*[0-9]:[0-9][0-9]\ [ap]m\]*) ;;
  *) [ "$kind" = reply ] && clean="[$tstamp] $clean" ;;
esac

# Say the session first (Adam, 2026-09-12: several sessions speaking in a row
# and no way to tell which one is talking). ~/.claude/speak-name-first exists =
# every track opens with the session's name: the /rename title, else the
# folder name with hyphens and underscores spoken as spaces. Mid-turn entries
# too, since each is its own track; not the Notification path, which already
# says "Waiting on you in <session>". The preview line is left alone, the
# row shows the name already. Settings ▸ Speech ▸ "Say the session name first".
if [ "$kind" = reply ] && [ -f "$HOME/.claude/speak-name-first" ]; then
  name=$(printf '%s' "${title:-$proj}" | tr '_-' '  ')
  clean="$name. $clean"
fi

# wake the deck before rendering so it's already watching when the audio
# lands — a cold start mid-render used to miss fresh arrivals
app_ok=1
# The bundle id catches an app the user moved (to /Applications, say); without
# it the afplay fallback below played the reply while the moved deck played it
# too, two voices at once (2026-09-25).
# The app at the path first; else the rebuilt one wherever it was moved; the
# old bundle id last (a user's own moved copy of the classic app).
# Already running: leave it alone. `open` tells a running app to show its window
# again, so a closed player came back with every reply (F-0012).
runs() { lsappinfo find "bundleID=$1" 2>/dev/null | grep -q ASN; }
if [ -n "$NEXT" ] && { [ -n "$QUIT" ] || { [ ! -d "$APP" ] && ! runs "$NEWID"; }; }; then
  # this app was quit, or isn't on this Mac: Next takes the reply
  runs "$NEXT" || open -g -a "$NEXTAPP" 2>>"$LOG" || {
    [ -n "$QUIT" ] && { echo "$(date) $sid SpeakySpeak Next could not be opened, and the other app was quit: not read" >> "$LOG"; exit 0; }
    app_ok=0; }
else
runs "$NEWID" ||
open -g -a "$APP" 2>/dev/null || open -g -b "$NEWID" 2>/dev/null || open -g -b com.adamraabe.SpeakySpeak 2>>"$LOG" || app_ok=0
fi

# audio first, manifest second, both via atomic rename — the deck only acts
# on .json files whose .m4a already exists
# Kokoro renders ~12dB quieter than say; normalize to the -16 LUFS speech
# standard while encoding: with ffmpeg where it is installed, else with the
# app's own encoder, so Homebrew is never needed for it. afconvert (no gain
# stage, plays too quiet) only if the app was moved or is older than 1.2.30.
FFMPEG=$(command -v ffmpeg || echo /opt/homebrew/bin/ffmpeg)
[ -n "${SPEAKYSPEAK_NO_FFMPEG:-}" ] && FFMPEG=/nonexistent   # tests only
ENCODER="${SPEAKYSPEAK_ENCODER:-$APP/Contents/MacOS/SpeakySpeak}"
convert_wav() {
  if [ -x "$FFMPEG" ]; then
    "$FFMPEG" -hide_banner -loglevel error -y -i "$1" \
      -af "loudnorm=I=-16:TP=-1.5:LRA=11" -c:a aac -b:a 96k "$2" >>"$LOG" 2>&1
  elif [ -x "$ENCODER" ] && [ -f "${ENCODER%/MacOS/*}/Resources/ENCODER" ] && "$ENCODER" --encode "$1" "$2" >>"$LOG" 2>&1; then
    return 0
  else
    afconvert -f m4af -d aac "$1" "$2" >>"$LOG" 2>&1
  fi
}

# Warm daemon (tts-daemon.py, launched by launchd) renders in ~0.5s vs the ~3s
# cold CLI. Ask it via a request file, but only when its heartbeat is fresh;
# on a stale/absent heartbeat, timeout, or error, fall through to the cold CLI.
# Both paths write the same .tmp-$id.wav, so the convert + say fallback below
# stay identical.
render_via_daemon() {   # writes "$QUEUE/.tmp-$id.wav"; returns 0 on success
  [ -f "$ALIVE" ] || return 1
  local amt; amt=$(/usr/bin/stat -f %m "$ALIVE" 2>/dev/null || echo 0)
  [ $(( $(date +%s) - amt )) -le 8 ] || return 1
  mkdir -p "$RENDER"
  local req="$RENDER/$id.req" mark="$RENDER/$id.done"
  rm -f "$mark"
  jq -n --arg text "$clean" --arg voice "$KOKORO_VOICE" --arg out "$QUEUE/.tmp-$id.wav" \
    '{text:$text, voice:$voice, out:$out}' > "$RENDER/.tmp-$id.req" || return 1
  mv "$RENDER/.tmp-$id.req" "$req"
  # Render time tracks text length (~285 chars/s measured on this Mac), so a flat
  # 20s ceiling was already marginal at 4k chars and full-turn text goes well past
  # it — every long reply would have fallen back to the cold CLI and re-rendered
  # the same words. Scale it: 15s slack + 1s per 80 chars (3x slower than observed),
  # in 0.05s ticks. A DEAD daemon is still bounded to ~8s by the liveness re-check
  # below; only a slow-but-alive one earns the extra grace.
  local cap=$(( 300 + ${#clean} / 4 ))
  local i=0
  while [ ! -f "$mark" ]; do
    sleep 0.05; i=$((i + 1))
    [ "$i" -gt "$cap" ] && { rm -f "$req"; return 1; }
    if [ $(( i % 40 )) -eq 0 ]; then                          # re-check liveness ~every 2s
      amt=$(/usr/bin/stat -f %m "$ALIVE" 2>/dev/null || echo 0)
      [ $(( $(date +%s) - amt )) -le 8 ] || { rm -f "$req"; return 1; }
    fi
  done
  local st; st=$(cat "$mark" 2>/dev/null); rm -f "$mark"
  [ "$st" = ok ] && [ -s "$QUEUE/.tmp-$id.wav" ]
}

rendered=0
engine_used=say
t0=$(date +%s)
if [ "$ENGINE" = kokoro ] && [ -x "$KOKORO_BIN" ]; then
  if render_via_daemon; then
    engine_used=kokoro-warm
    # the daemon's word timings, kept for the manifest (the iPhone's read-along)
    [ -s "$QUEUE/.tmp-$id.wav.words.json" ] && mv "$QUEUE/.tmp-$id.wav.words.json" "$QUEUE/.tmp-$id.words.json"
  else
    "$KOKORO_BIN" --model "$KOKORO_MODEL" --voice "$KOKORO_VOICE" --join_audio \
         --file_prefix "$QUEUE/.tmp-$id" --text "$clean" >>"$LOG" 2>&1 \
      || true
    engine_used=kokoro-cold
  fi
  if [ -s "$QUEUE/.tmp-$id.wav" ] && convert_wav "$QUEUE/.tmp-$id.wav" "$QUEUE/.tmp-$id.m4a"; then
    rendered=1
  else
    echo "--- $(date) $sid kokoro render failed, falling back to say" >> "$LOG"
    rm -f "$QUEUE/.tmp-$id.m4a"
    engine_used=say
  fi
  rm -f "$QUEUE/.tmp-$id.wav" "$QUEUE/.tmp-$id.wav.words.json"
fi
# timings only describe the Kokoro audio they came with
[ "$rendered" = 1 ] || rm -f "$QUEUE/.tmp-$id.words.json"
if [ "$rendered" != 1 ]; then
  say_voiceargs
  if ! printf '%s' "$clean" | say "${VOICEARGS[@]}" "${RATEARGS[@]}" -o "$QUEUE/.tmp-$id.m4a" --data-format=aac; then
    echo "--- $(date) $sid say render failed" >> "$LOG"
    rm -f "$QUEUE/.tmp-$id.m4a"
    # roll .seen back to what it was when this hook gated (only if no later
    # hook has advanced it), so a transient TTS failure does not permanently
    # consume the reply — the stated .seen design is "advances when text is
    # actually spoken". The success path still writes .seen at gate time,
    # which is what keeps concurrent gathers from double-speaking.
    [ -n "$uuid" ] && [ "$(cat "$SEEN" 2>/dev/null)" = "$uuid" ] && { printf '%s' "$last_seen" > "$SEEN"; give_back; }
    exit 0
  fi
fi

# the user may have hit the power button while a long reply rendered
if [ -f "$HOME/.claude/speak-off" ]; then
  echo "--- $(date) $sid speech turned off mid-render, dropping" >> "$LOG"
  rm -f "$QUEUE/.tmp-$id.m4a" "$QUEUE/.tmp-$id.words.json"
  exit 0
fi
mv "$QUEUE/.tmp-$id.m4a" "$QUEUE/$id.m4a"

# full cleaned text rides along so the app can re-render queued items when a
# new voice is picked (older manifests without it just keep their audio).
# For the iPhone's read-along (Adam, 11/30): `md` is the reply as Claude wrote
# it, markdown and code included, to show formatted; `words` is when each
# spoken word starts and ends (the warm daemon only; absent otherwise).
WORDS_FILE="$QUEUE/.tmp-$id.words.json"
[ -s "$WORDS_FILE" ] || WORDS_FILE=/dev/null
# `link` is the session on claude.ai, for the iPhone's "Open in Claude" (11/30).
# Only from what Claude Code records about THIS session, never from text found in
# the transcript: until 12/19 the last "Claude-Session: ..." line anywhere in it
# won, so a side session that had read the git log (every commit carries its own
# session's link) opened the main session instead. First the live session file
# (Remote Control on), then the transcript's own bridge_status entry; absent otherwise.
link=""
bridge=$(jq -rs --arg sid "$full_sid" \
  '[.[] | select(.sessionId == $sid and (.bridgeSessionId // "") != "")] | sort_by(.updatedAt) | last | .bridgeSessionId // empty' \
  "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"/sessions/*.json 2>/dev/null)
if [ -n "$bridge" ]; then link="https://claude.ai/code/$bridge"
elif [ -f "$t" ]; then
  link=$(grep -F '"bridge_status"' "$t" 2>/dev/null | jq -rR --arg sid "$full_sid" \
    'fromjson? | select(type == "object" and .type == "system" and .subtype == "bridge_status" and (.sessionId // $sid) == $sid) | .url // empty' 2>/dev/null | tail -1)
fi
printf '%s' "$link" | grep -Eq '^https://claude\.ai/code/session_[A-Za-z0-9]{10,}$' || link=""
md=""; [ "$kind" = reply ] && md=$text
if jq -n --arg session "$sid" --arg project "$proj" --arg title "$title" --arg preview "$preview" --arg text "$clean" --argjson created "$stamp" \
  --arg md "$md" --arg link "$link" --slurpfile words "$WORDS_FILE" \
  '{session: $session, project: $project, title: $title, preview: ($preview | .[0:120]), text: $text, created: $created}
   + (if $md != "" then {md: $md} else {} end)
   + (if $link != "" then {link: $link} else {} end)
   + (if ($words | length) > 0 then {words: $words[0]} else {} end)' \
  > "$QUEUE/.tmp-$id.json"; then
  rm -f "$QUEUE/.tmp-$id.words.json"
  mv "$QUEUE/.tmp-$id.json" "$QUEUE/$id.json"
else
  # a truncated manifest must not be promoted, and the orphan m4a would hold
  # its id slot until the 2-day sweep; roll .seen back (only if still ours)
  # so the reply is not permanently consumed by a failed write
  rm -f "$QUEUE/.tmp-$id.json" "$QUEUE/$id.m4a" "$QUEUE/.tmp-$id.words.json"
  [ -n "$uuid" ] && [ "$(cat "$SEEN" 2>/dev/null)" = "$uuid" ] && { printf '%s' "$last_seen" > "$SEEN"; give_back; }
  echo "--- $(date) $sid manifest write failed" >> "$LOG"
  exit 0
fi

# ONE success line per spoken reply. Until 2026-08-17 this log recorded only
# failures, so a healthy install produced an EMPTY hook.log and INSTALL.md's
# verification read that as "hook never fired" (Sasha's install report, 3b).
echo "$(date) $sid spoke $id engine=$engine_used chars=${#clean} secs=$(( $(date +%s) - t0 ))" >> "$LOG"

if [ "$app_ok" != 1 ] && [ ! -f "$HOME/.claude/speak-sound-off" ]; then
  # fallback if the app is missing: serialized afplay (lock dir = the queue's mutex)
  echo "--- $(date) $sid SpeakySpeak missing, afplay fallback" >> "$LOG"
  # same staleness breaker as MIDLOCK: a hook killed while holding the lock
  # otherwise blocks every later fallback forever (broken-install path, the
  # population least able to debug it)
  if [ -d "$SPEECH_ROOT/.lock" ]; then
    llmt=$(/usr/bin/stat -f %m "$SPEECH_ROOT/.lock" 2>/dev/null || echo 0)
    [ $(( $(date +%s) - llmt )) -gt 600 ] && rmdir "$SPEECH_ROOT/.lock" 2>/dev/null
  fi
  i=0
  while ! mkdir "$SPEECH_ROOT/.lock" 2>/dev/null; do
    sleep 0.5
    i=$((i + 1))
    [ "$i" -gt 600 ] && exit 0
  done
  trap 'rmdir "$SPEECH_ROOT/.lock" 2>/dev/null; cleanup_all' EXIT
  afplay "$QUEUE/$id.m4a"
fi
exit 0
