# SpeakySpeak

[![SpeakySpeak on a Mac: the list of replies on the left, every reply in full on the right with the passage being read lit, and the player along the bottom.](docs/hero.png)](https://speakyspeak.com)

**A Mac app that puts every Claude Code reply in one easy-to-read feed, and reads them aloud.** When Claude finishes a turn, a Stop hook renders the reply with a local neural voice and the app plays it. Replies play **one at a time**, so several Claude Code sessions can run at once without talking over each other, and each reply's words are on screen, lit as they're spoken.

The voice runs on your Mac. No cloud text to speech, no API keys, no subscription. Free and MIT-licensed.

It is a playback layer, not a voice mode: it never touches your input, so you keep typing normally and just hear the answers.

SpeakySpeak is independent: it isn't made by or affiliated with Anthropic.

## How to use it

[GUIDE.md](GUIDE.md) is the full reference: how a reply gets from Claude to your ears, every control, what plays by itself, and a suggested setup for running several sessions at once.

## Feedback

Found a bug or want something changed? Email **[hi@speakyspeak.com](mailto:hi@speakyspeak.com)** and a human reads it and replies. Prefer public tracking? Open a [GitHub Issue](https://github.com/radam5000/speakyspeak/issues). In the app: the gear ▸ About ▸ Report an issue.

## Claude installs it – that's the point

You paste one prompt into Claude Code and **your own Claude installs it**, checking every step against its expected result as it goes ([INSTALL.md](INSTALL.md) is written for it). Why:

- Every user of this app already has Claude Code – the installer is sitting right there.
- The riskiest step is merging the hook into your existing `~/.claude/settings.json` without clobbering it. Claude reads your config and merges carefully; a blind script can't.
- Afterwards the same Claude can customize it – a different voice, when it speaks, what it skips – because it just read how it works.

```
Install SpeakySpeak on this Mac: clone https://github.com/radam5000/speakyspeak
and follow INSTALL.md step by step, verifying each step.
```

Prefer to drive? INSTALL.md doubles as a human walkthrough – every step is one command plus its expected output.

## What you need

| You need | Why | If you don't have it |
|---|---|---|
| **A Mac on macOS 15.6 or newer** | The app needs it | System Settings ▸ General ▸ Software Update |
| **Claude Code**, signed in, on this Mac: terminal, desktop app, VS Code or Cursor | Its replies are what you hear. Claude Code on the web, or over SSH on another machine, can't reach this Mac's speakers | [Get Claude Code](https://code.claude.com/docs) |
| **Apple's command line tools**, free | They bring git, which gets SpeakySpeak and its updates. Full Xcode works too, but you don't need it | Your Mac offers them: click Install. About 1.3 GB, and macOS may ask for your Mac password |
| **Internet, and about 1.5 GB free** (3 GB with Apple's tools) | The voice is downloaded once, then works offline | `./setup.sh --no-neural` skips it and uses the macOS voice |

Optional: **Apple silicon** (M1 or newer) gets the neural voice; an Intel Mac uses the macOS voice. The neural voice speaks **English** only. **iCloud** carries your replies to the SpeakySpeak app for iPhone and iPad (in public beta: [join it on TestFlight](https://testflight.apple.com/join/mKDku7Kh)); without it the Mac works the same on its own.

Not needed: Homebrew, an API key, another account or subscription, Xcode, or permission to use your microphone.

## Install

```sh
git clone https://github.com/radam5000/speakyspeak.git
cd speakyspeak && ./setup.sh
```

`setup.sh` is the whole install in one command: it checks the Mac and says what to fix in plain words, installs the voice, downloads the app (signed and notarized by Apple, and checked before it is installed), adds the hooks to `~/.claude/settings.json` (add-only, backed up first), says hello out loud and checks the result. Safe to run again. `./uninstall.sh` takes it all out.

The rest of this README is how it works inside.

---

## How it works

- `~/.claude/hooks/speak-reply.sh` (the Stop hook) – wakes the app, renders each reply with Kokoro (falls back to `say`), and drops `<epoch>-<sid>.m4a` + `.json` into `/tmp/claude-speech/queue/`. The same script on the `Notification` hook speaks "Waiting on you in …" when Claude needs you, and on `PostToolUse` reads a long run as it works when `speak-when` asks for it. `session-end.sh` tidies up when a session ends.
- `~/Applications/SpeakySpeak.app` – the app. It takes in each finished reply from the queue, keeps it in `~/Library/Application Support/SpeakySpeak/Replies/`, plays one at a time, and saves each reply to the user's own iCloud (a private CloudKit database) for their iPhone and iPad. It is downloaded ready to run, signed with a Developer ID and notarized by Apple, because iCloud only works for an app the developer signed.
- **The queue contract** – the app plays anything dropped into `/tmp/claude-speech/queue/` as `<epoch>-<sid>.m4a` plus a matching `<epoch>-<sid>.json` (`session`, `project`, `title`, `preview`, `text`, `created`; optional `md` and `words`), written audio first and manifest second, each by atomic rename. Any engine that honours it works, so a tool that can't run Claude Code hooks can still feed it.
- Logs: `/tmp/claude-speech/hook.log` (hook), `~/Library/Logs/SpeakySpeak/new.log` (app).

## Voice engine

Default engine is **Kokoro-82M**, a local neural TTS running on MLX – free, on-device, and about 30 times faster than real time on an M3 Pro once loaded.

**Warm daemon (the speed path).** Spawning the Kokoro CLI cold on every reply paid a ~3s model-load tax each time. `hooks/tts-daemon.py` (a LaunchAgent, `com.adamraabe.speakyspeak-tts`) loads Kokoro **once** at login, warms the MLX graph, and then renders each reply in ~0.3–0.9s. The Stop hook talks to it through a filesystem request queue (`/tmp/claude-speech/render/*.req` → `<out>.wav` + `*.done`, with a `daemon.alive` heartbeat), and **only** when the heartbeat is fresh – on a stale/absent heartbeat, timeout, or error it falls straight through to the cold CLI (then `say`), so the daemon is a pure speedup with no new failure mode. `install.sh` writes + bootstraps the LaunchAgent (skipped if mlx-audio isn't installed). Logs: `/tmp/claude-speech/tts-daemon.log`. Runs offline (`HF_HUB_OFFLINE=1`).
 Installed as a uv tool (pinned: `uv tool install --python 3.12 "mlx-audio[tts]==0.4.1" --with "misaki[en]" --with "en_core_web_sm @ <spacy-models release wheel URL>"`; 0.4.4 has a length-dependent broadcast_shapes regression, [issue #784](https://github.com/Blaizzy/mlx-audio/issues/784) – re-test newer versions before unpinning). espeak-ng comes inside that environment (`espeakng_loader`), and `setup.sh` freezes the dependency set with `--exclude-newer`. If the binary is missing or a render fails, the hook falls back to `say` automatically.

Knobs: `~/.claude/speak-engine` (`kokoro` | `say`; absent = kokoro when installed), `~/.claude/speak-voice-kokoro` (default `bf_lily`; ~54 voices in the model card – new voices need one online render to cache, since the warm daemon runs offline; `install.sh` pre-caches the active one). `say`-only knobs: `~/.claude/speak-rate` (wpm), `~/.claude/speak-voice` (absent = best installed voice is probed – Premium/Enhanced preferred, system default as last resort, so a fresh Mac never fails silent). The app only cares about the .m4a/.json contract, so any engine that produces those works. The gear menu's Voice and Read replies write `speak-voice-kokoro` and `speak-when` and read them again, so a change made either way shows in both.

## What gets spoken

**The whole turn's prose, not just its last paragraph.** A reply is usually split across several assistant text entries with tool calls between them – an answer, an artifact publish, a closing note. The hook once spoke only the final entry, so everything before the last tool call went unread. Two separate jobs do this now, and it matters that they stay separate:

- `extract()` is the **gate** – it decides *when* to speak, and only fires once the transcript's last assistant entry is a settled text entry. This is what keeps mid-turn preambles and the Stop-event flush race from being mistaken for the reply. Don't repurpose it. Since 2026-11-21 the gate also uses the Stop hook's `last_assistant_message` field when Claude Code sends it: only the entry carrying that text opens the gate, a reply already in `.seen` stays silent at once (Stop also fires on `/clear` and `/compact`), a reply whose turn is over is found even when the next turn has already written something below it, and if the transcript never shows the reply within 30 seconds the field alone is spoken instead of nothing. Without the field the gate works as before. `hook.log` says `gate: matched last_assistant_message` when the field was used.
- `gather_turn()` decides *what* – every assistant text entry back to the nearer of two boundaries: the last real user message, or the entry that was already spoken (its uuid is recorded in `/tmp/claude-speech/.seen-<sid>`, so a turn that resumes without a new user prompt doesn't re-read everything). Tool results, meta injections, and the `system`/`frame-link`/`mode` bookkeeping entries are not turn boundaries; subagent (sidechain) and thinking blocks are excluded.

The gathered text is used only when it still **ends with** the entry the gate settled on; otherwise the hook falls back to that entry alone, so the widening can never speak something the gate didn't approve. Side effect worth knowing: in a long agentic turn you now also hear the short progress lines ("Now the wiki-link fix itself."), because those are on screen too.

## Listenable text

Before rendering, `speak-reply.sh` rewrites the reply into something tuned for the ear, not the eye (the `clean=` block – one Unicode-aware `perl` pass between dropping code fences and stripping markdown symbols):

- emoji / icons / symbol glyphs → removed; arrows (→, `->`, `=>`) → "to"
- markdown table divider rows and `---` rules → dropped
- slash-commands (`/code-review`) → spoken words ("code review")
- markdown links `[text](url)` → just the text; bare URLs → "link"
- long/absolute paths (`~/Development/speakyspeak/main.swift`) → basename ("main.swift"); so are relative file paths (`src/app/page.tsx` → "page.tsx")
- leftover markdown (`*_\`#>|`), list bullets, and double-spaces → cleaned up

It's a *light* pass – inline identifiers and prose are left intact; it only strips what reads as gibberish aloud. Gotcha for future edits: running a nested `s///` inside the perl replacement clobbers `$1` (the captured leading space) – the slash-command rule uses `tr///r` for exactly this reason.

## Updates and your own changes

Once a day the app reads this repo's `VERSION`. When it is newer, the menu bar menu offers **Update to Version N…**, which runs `scripts/update.sh` in the clone `install.sh` recorded: it sets uncommitted edits aside, rebases the branch onto the update (a fast-forward when there are no local commits), puts the edits back, runs `./install.sh` (which downloads the new app) and relaunches. If your own changes clash with the update, it stops and leaves the clone exactly as it was; `/tmp/claude-speech/update.log` has the detail.

## Where the history is

Release notes for every version are in [CHANGELOG.md](CHANGELOG.md). Dev history from before this repo existed lives in a different repo: `git -C ~/.claude log -- tools/speakyspeak tools/claude-speak tools/speech-deck`.

## License

MIT. See [LICENSE](LICENSE).
