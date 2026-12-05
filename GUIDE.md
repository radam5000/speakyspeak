# SpeakySpeak: the full guide

Install instructions are in [INSTALL.md](INSTALL.md), and [speakyspeak.com/howto](https://speakyspeak.com/howto) is the five-minute visual tour with real screenshots. This is the full reference for after it's running: how to set up Claude Code so listening actually works, and what every setting does.

- [How SpeakySpeak works](#how-speakyspeak-works)
- [The player, in two sizes](#the-player-in-two-sizes)
- [When you talk](#when-you-talk)
- [Set this up first](#set-this-up-first)
- [Timestamps in your replies](#timestamps-in-your-replies)
- [A suggested way to work](#a-suggested-way-to-work)
- [Every setting, explained](#every-setting-explained)
- [The ⋯ menu](#the--menu)
- [Plain text knobs](#plain-text-knobs)
- [Changing it yourself](#changing-it-yourself)
- [When something seems wrong](#when-something-seems-wrong)
- [Feedback: how to reach me and what happens next](#feedback-how-to-reach-me-and-what-happens-next)

## How SpeakySpeak works

The whole trip, from Claude finishing a reply to you hearing it:

1. **Claude Code finishes a reply.** Claude Code runs a small script at that moment, a Stop hook that install.sh put in `~/.claude/hooks/speak-reply.sh`. In the "as it works" read modes it also runs after each tool call, so long runs are read as they happen. When Claude is waiting on you (a permission question, say), it plays a chime and queues "Waiting on you in" plus the session name.
2. **The hook picks the words.** It reads the session's transcript and takes everything Claude wrote since your last message, so a reply split around a tool call is read in one piece and nothing is read twice.
3. **It cleans them up for listening.** Code blocks are dropped. Links read as their text, bare web addresses as "link", file paths as just the file name, slash commands as words ("code review"), arrows as "to", and emoji and markdown symbols disappear. The reply opens with the time it finished, and with the session name too if you turn that on.
4. **Your Mac turns it into audio.** With the Kokoro neural voice installed, a small always-on helper renders it in about half a second; otherwise the macOS voice reads it. The audio is evened out to normal speech loudness. Rendering happens on your Mac: the text of your replies never leaves it.
5. **It joins the queue.** Each reply becomes an audio file plus a note with its session, time and text in `/tmp/claude-speech/queue/`.
6. **The deck plays them, one at a time.** The menu-bar icon turns orange with bars moving over it while a reply plays, and is crossed out when nothing will be heard, with an orange dot if replies are waiting. Nothing ever talks over anything else, and ⌃⌥⌘Space silences the current reply from any app. See [The player, in two sizes](#the-player-in-two-sizes) and [When you talk](#when-you-talk).

A few things sit around that loop:

- **The Claude strip** (optional, Settings ▸ Player ▸ Show Claude usage and status). Along the bottom of the deck and the mini player: three dials for your plan usage, three dots for status.claude.com, and your Claude Code version. It asks Anthropic for your usage with your own Claude Code sign-in, every 5 minutes. Click anywhere on it to open a drawer below with the details: when each limit resets, each service's status, and a link to what's new. A blue NEW badge means Claude Code just updated itself, or a newer one is out than the one you have. The circular arrow checks everything again right away, reading the newest Claude Code version straight from GitHub. If your Claude Code is on the stable channel (`autoUpdatesChannel` in its settings), "newer" means npm's stable version instead, so it only tells you about a version you can install.
- **Updates.** Once a day SpeakySpeak checks whether a new version is out. When one is, an ↑ appears next to the menu-bar icon and Settings ▸ About has an Update button. It pulls the new version into the folder you installed from, rebuilds and relaunches in about a minute, and keeps any changes you made yourself (see [Changing it yourself](#changing-it-yourself)). A reply you paused stays paused through the relaunch, at the same spot, so an update never starts talking by itself.
- **Two Macs, one pair of AirPods.** Put the other Mac's Tailscale address in `~/.claude/speak-peer` on each. Before one starts a reply by itself, it asks the other whether it is speaking and waits its turn; if both want to start at the same moment, one goes first. This needs Tailscale running on both Macs: if one can't reach the other, each speaks as if it were alone.

- **Your iPhone (in testing, not released yet).** With your iPhone's Tailscale address in `~/.claude/speak-phone`, the app answers that phone, and only that phone, over Tailscale: the SpeakySpeak iPhone app shows every reply of the last 7 days, newest on top, heard ones dimmed, controls the deck, and with "Play on iPhone" plays the replies itself while this Mac queues silently. Heard, not heard and removed stay the same on both. The sound follows the play button: press play on the iPhone and the replies play there while this Mac goes quiet; press play on this Mac (or click a reply) and they come back here, from the same word. Pause only pauses, so the iPhone can sit beside you showing the text while the Mac plays. The header pill says where replies play. No file means none of this runs.

What leaves your Mac: the daily update check, and, only if you turn on the Claude strip, the usage, status and Claude Code version checks. If you set up `speak-phone`, your replies go to your own iPhone over your own Tailscale network. The app sends nothing about you or your replies anywhere else.

## The player, in two sizes

There is one player. It is either small (the mini player) or big (the full deck, which adds the list of what's next), never both at once.

| Control | What it does |
| --- | --- |
| **The menu-bar icon** | Shows or hides the player, at the size you last used. |
| **The X, top left** | Puts the player away until the next reply. ⌘W does the same on the full deck. |
| **The two arrows, beside the X** | Switch size. Both players have the X and the arrows side by side at the top left. The full deck grows right and down from that corner and shrinks back into it, so the arrows stay under your pointer. |
| **Right-click** on the player, the full deck or the icon | One short menu, the same everywhere: **Mute all sessions**, **Hide until the next reply**, **Settings…** and **Quit SpeakySpeak**. |

Move the mini player by dragging it anywhere, and the full deck by its top row; resize the full deck from any edge. It floats on top until you put it away. A player you open yourself stays up, playing or not.

The full deck is the list of replies, and the list is the player. It is laid out like the iPhone app, top to bottom:

- **The header**: the X and the size arrows at the left, in the middle the session of the reply playing (or the last one played) (it steps aside when the window is narrow), then where replies play (**On the iPhone** while the iPhone plays them, click to bring them back to this Mac; **On the Mac** while the iPhone app is open, click to send them there) and the **⋯** menu.
- **The list**: one column, every reply in time order, newest on top. Nothing moves when a reply has been heard. A filled dot means not heard; a heard reply has a ✓ in its session's colour and fades well back. A thin line joins replies from the same session that sit next to each other, and each session has its own soft colour. At each row's right, in grey: when the reply was written and how long it plays ("12:05 PM · 2:31"). **NEXT** marks the reply that plays after this one. Click a row to play it now.
- **The open row**: the reply being spoken is open right where it sits in the list, tinted, with a pulsing dot. Its text stays still and the sentence being spoken is lit, with the sentences around it dimmed. The row is as tall as the reply, up to three lines; when the voice gets past the third line, the text slides up. With nothing playing, the last reply played stays open, unlit, so you keep your place.
- **Read along**: the open row is a card lifted off the page. Click it, or swipe from right to left with two fingers on the trackpad, and the list slides away to the left while the card slides over the window with every reply on one page, in the list's order (newest on top), laid out as Claude wrote it (lists, headings, code). The reply playing sits on a warm tint, replies still to come have a filled dot and full-strength words, and played replies have a ✓ and lighter words. The playing one has its spoken sentence lit, and the page follows the voice, on into the next reply when it starts. Scroll it yourself and it stays where you put it; **Return to spoken reply**, in the line over the player's buttons, brings it back. A thin scroll bar at the right shows where you are, with an orange mark at the reply playing; it fades two seconds after you stop scrolling. Click any passage to hear that reply from there, or a reply's name to play it from the start. The page fills the window, and the open row carries a small arrow at its right that says it opens. An arrow in the middle of the page's left margin leads back: click it, or swipe from left to right with two fingers, and it all slides back. For a session with Remote Control on, a small **Open in Claude** sits at the bottom right of its reply. While the page is out, the line over the buttons says what plays next; in the list, how many replies wait shows at the list's bottom right.
- **Muting a session**: **⋯ ▸ Mute by session…** opens a small panel with every session in the list; tick a session to mute it, untick it to hear it again, as many as you like, and click outside to close it (on the iPhone the Mute by session menu stays open the same way). Right-click a row or a session's header for **Mute this session** too. A muted session folds to one line, for example "markemark · muted · 6 replies", with an **Unmute** button.
- **The bar at the bottom**: "Next:" names the reply that plays after this one, and the right side counts the replies still to play ("3 waiting"). Under it are the scrubber with its times, then one row: speed, back, 10 seconds back, play or pause, 10 seconds ahead, skip, and volume.

Newer replies land on top, so your place moves down the window. The list scrolls gently to keep the open row in view. If you have scrolled away yourself it stays where you put it: **Return to spoken reply**, in the line over the player's buttons, brings you back, and an "n newer above" note counts replies that landed out of sight. The list has the same fading scroll bar as the read-along page; click its orange mark to go to the reply playing.

## When you talk

Start dictating, or join a call, and SpeakySpeak gets out of the way. When another app turns the microphone on, the reply that is playing pauses and new ones wait. When the microphone goes off, it carries on from two seconds back, so you don't lose the sentence you talked over.

- **The player says who it's waiting for**, for example "Waiting: MacWhisper is using the microphone". So does the menu-bar icon when you hover it. If nothing is on screen and the wait lasts more than about 10 seconds, the mini player comes up to say so (unless you chose Only when I open it).
- **Pressing play always plays.** That reply then plays to its end, even if the microphone comes and goes. Once the microphone has gone off, the next reply pauses as usual. (Some dictation apps mute your Mac while they record, so you may hear nothing until you stop.)
- **An app that keeps the microphone on all day** (some noise removers and recorders do) holds replies until it lets go. Press play once, or turn this off: untick **Pause while you dictate** in Settings (also in Settings ▸ Speech).
- **Apple's own speech service doesn't count**, because it can hold the microphone with nobody talking. Dictation that goes through it won't pause a reply.

SpeakySpeak never listens. It asks macOS which apps have the microphone on, which needs no microphone permission and records nothing.

## Set this up first

Two changes, about five minutes, and they matter more than anything else in this guide.

1. **Pick a voice you can stand for hours.** Settings ▸ Voice, press ▶ to hear each one. The default is `bf_lily`.
2. **Decide when it should read.** Settings ▸ Read replies. If you start long runs and walk away, choose "As it works, skipping short lines" so you hear progress instead of silence.

## Timestamps in your replies

If you run more than one Claude Code session, replies pile up while you're away. Ten minutes later you're listening to a queue and every reply sounds equally current, when some of them are half an hour old.

SpeakySpeak does this for you: every spoken reply opens with the time it finished, "three forty-two p m", so a backlog is legible by ear. The same time shows, once, at the right of each row of the queue (with how long the reply plays) and in the mini player; it is not printed again in the reply's text. Nothing to set up.

If you added the old `CLAUDE.md` rule that had Claude open each reply with `[H:MM am/pm]`, you can take it out. It still works (a reply that already opens with a time is not stamped twice), it just costs Claude a `date` call every reply.

Claude Code's own `showMessageTimestamps` setting puts times in the terminal too; its display is gated server side, so it may show nothing for your account yet.

`showTurnDuration` is a separate setting that does work, and it pairs well: the start time plus "Cooked for 4m 12s" tells you when the answer actually landed.

## A suggested way to work

None of this is required. One session works fine on its own. This is the setup that made SpeakySpeak worth building.

**A window per project, each its own colour.** When you hear a reply, you already know which window to look at. This is how Adam runs it in iTerm2, and your Claude can set it up for you (INSTALL.md offers it once at the end of the install). Four settings make the whole title bar take the colour, with nothing grey left over; set them once, then right-click any window's title bar and pick a colour dot. New windows open uncoloured.

1. Settings ▸ Appearance ▸ General ▸ Theme: **Minimal**.
2. Settings ▸ Appearance ▸ Tabs ▸ check **Show tab bar even when there is only one tab**.
3. Settings ▸ Advanced, search `left of the tab bar`, set "In the Minimal theme, should the area left of the tab bar be treated as part of the first tab?" to **Yes**.
4. Optional: Settings ▸ Advanced, search `new tab button`, set "Remove the new tab button from horizontal tab bars?" to **Yes**, if you never use the + button.

Windows already open keep the old look until you reopen them. The same four from the terminal, with iTerm2 quit first (if your Claude runs inside iTerm2, quitting ends its session, so use the Settings steps above instead):

```sh
defaults write com.googlecode.iterm2 TabStyleWithAutomaticOption -int 5
defaults write com.googlecode.iterm2 HideTab -bool false
defaults write com.googlecode.iterm2 MinimalTabStyleTreatLeftInsetAsPartOfFirstTab -bool true
defaults write com.googlecode.iterm2 RemoveAddTabButton -bool true   # the optional step 4
```

**Name your sessions.** `/rename newsletter` gives that session a name, and the full deck and the mini player use it instead of the folder name. Worth doing when two sessions live in the same repo.

**Hear which session is talking.** Settings ▸ Speech ▸ **Say the session name first**. Every reply then opens with its session name (the `/rename` name, or the folder), so when several sessions speak in a row you know which project each one is about without looking.

**Start long runs, then walk away.** Set Read replies to "As it works, skipping short lines" and you'll hear the steps that matter without hearing "Let me check that."

**Clear the list before you walk away.** While you're at the computer reading everything as it lands, pause playback. When you kick off runs and leave, clear the list first (**⋯ ▸ Delete all**, or **Clear played** for just the played ones): once you've read everything there's no harm in it, and every reply you hear after that is news, not backlog.

**Group by session when several are running.** **⋯ ▸ Group by session ▸ By session**, and **Play next ▸ Oldest reply**. Each session's replies then play as one run, in the order they happened, instead of all the sessions interleaved newest first. See [the ⋯ menu](#the--menu).

**Two Macs? Give each one a different voice.** Settings ▸ Voice on each machine. You'll know which Mac is talking without looking. If both drive the same AirPods, put the other Mac's Tailscale IP in `~/.claude/speak-peer` on each and they'll take turns instead of cutting each other off.

## Every setting, explained

Open Settings from **⋯ ▸ Settings…** on the full deck, or right-click the menu-bar icon.

### Speech

| Setting | What it does |
| --- | --- |
| **Speak Claude's replies** | The master switch. Off means replies aren't turned into audio at all. Different from Mute, which keeps building the queue silently. |
| **Read replies** | *When* it speaks. **When Claude finishes** reads a reply once Claude stops and waits for you. **As it works, skipping short lines** reads each step of a long run but stays quiet for short connective lines, which matters when Claude asks you to do something twenty minutes into a run that hasn't ended. **As it works, every line** reads all of them. install.sh registers the PostToolUse hook these need (INSTALL.md step 5 checks it). |
| **Voice** | Which voice speaks. Kokoro voices when the neural engine is installed, otherwise your macOS voices. ▶ previews the selected one. Changing it re-renders whatever is still queued, so you don't get a mix. |
| **Rate** | Words per minute, for macOS voices only. Kokoro speed is the playback speed selector instead. |
| **Say the session name first** | Every reply opens with its session name, so several sessions speaking in a row are easy to tell apart. |
| **Pause while you dictate** | On by default. A reply pauses while another app has the microphone on and carries on when it goes off; a reply you paused yourself stays paused. [Details above](#when-you-talk). |

### Playback

Speed, volume and mute live on the full deck's bottom bar, not in Settings: the pill at the left end opens a menu of speeds from 0.8× to 2×, and the speaker at the right end opens **Mute** and the volume slider. Every reply is loudness-normalized before it plays, so 100% is normal speech level and replies match each other. All three persist across restarts.

### Player

| Setting | What it does |
| --- | --- |
| **Mini player comes up** | When the mini player appears on its own. **With each reply** appears with a reply and fades after. **Always** keeps it on screen. **Only when I open it** never pops it up: open it from the menu-bar icon. A mini player you open yourself stays until you put it away, in every mode. Drag it anywhere and it stays there. The same choice is in the right-click menu of the mini player, the full deck and the menu-bar icon. |
| **Keep the full deck on top** | On by default: the full deck stays above your other windows. Turn it off and it goes behind the app you click, like any other window. The mini player always stays on top. |
| **Show Claude usage and status** | Off by default. Turns on the Claude strip: usage dials, status dots and your Claude Code version along the bottom of the deck and the mini player. It uses your Claude Code sign-in to ask Anthropic for your usage. See [How SpeakySpeak works](#how-speakyspeak-works). |

The players have one look, matched to the Claude app: white or near black with your Mac, plain type, the orange of the play button.

### About

| Row | What it does |
| --- | --- |
| **Check for updates** | Checks for a new version now (it also checks by itself once a day). When one is out, the row becomes an Update button. |
| **Help** | **Guide** opens this guide inside the app; **What's new** opens the release notes. The five-minute visual tour is at [speakyspeak.com/howto](https://speakyspeak.com/howto). |
| **Report an issue** | **Email** opens an email to hi@speakyspeak.com with your version, engine and recent log lines filled in; **Ask Claude** copies a prompt that has your own Claude Code gather the logs and write the report. More in [Feedback](#feedback-how-to-reach-me-and-what-happens-next). |

### Controls on the full deck

Everything that isn't a play button is in the **⋯** menu at the top: play order, where played replies go, grouping, Mute by session, Mute all sessions, Mark all as heard, Clear played, Delete all and Settings. The list and the read-along page show a reply the same way: not heard is a filled dot and full-strength words, the one being spoken sits on a warm tint, heard is a ✓ with faded words. [Details below](#the--menu). Hovering a control puts what it does on the "Next:" line above the scrubber.

Click a row to play that reply now, and click the open row to read along. Hovering a row adds **Remove** for that one reply. Right-click a row for **Play now**, **Open in Claude**, **Play this session next**, **Mute this session**, **Remove**, and **Mark as heard** (it will not play) or **Mark as not heard** (it goes back in the queue and plays in its turn).

Grouped by session, each session has a header that stays at the top while you scroll its replies: a fold arrow, the name, how many you haven't heard and how many replies. One session is open at a time: click a folded header to open that session, and the others fold; click an open header to fold it. A folded session still shows the reply playing, and its newest line. Option-click a header to open or fold that one alone and leave the others as they are; **⋯ ▸ Open every session** opens them all. Right-click a header for **Fold** or **Open**, **Play this session next**, **Mute this session** and **Remove its queued replies**. A muted session shows only its header, with **Muted** and an **Unmute** button.

Removed the wrong one? Press **⌘Z** with the deck in front: it brings back what the last X, **Clear played** or **Delete all** took away, played replies still marked played. Press it again to go further back; **⇧⌘Z** removes them again. Undo lasts until SpeakySpeak quits, and it never starts a reply playing.

### Elsewhere

| Control | What it does |
| --- | --- |
| **Skip** (⏭) | Stops the current reply and moves to the next one. Unlike Mute, it doesn't stop the pipeline, it just drops the one you don't want. |
| **⌃⌥⌘Space** | Quiet now, from any app. Silences the current reply and moves on. Does nothing when nothing is playing. |
| **Space, ← →, ↑ ↓** | With a player in front: Space plays and pauses, → goes on a sentence (past the last one, to the next reply), ← goes back a sentence, ↑ plays the reply in the row above, ↓ the row below, as the list (or the read-along page) shows them. |
| **AirPods stem** | One click pauses, two skips ahead, three restarts or steps back. |

## The ⋯ menu

The ⋯ button at the top of the full deck, the one place for options; the iPhone's ⋯ is the same menu with the same words. The four options open to their choices; your Mac and your iPhone share them, so a change on one shows on the other. Its choices are remembered. **Mute all sessions** sits right under **Mute by session…**; **Settings…** is at its foot.

**Play next**: **Newest reply** or **Oldest reply**. This is the play order: with Newest reply, a reply that arrives while another plays is the next one you hear.
**Played replies**: **Stay in place** (every reply in time order, newest on top) or **Move to the bottom** (Up next in play order, then Played). This changes only how the list looks, never what plays next.
**Group by session**: **One list** or **By session**. With By session, **Fold every session** and **Open every session** appear here too.
**Mute by session…**: a small panel with every session in the list; it stays open while you tick. Tick a session to mute it (its replies fold to one line and are not spoken); untick it to hear it again.
**Mark all as heard**: everything waiting counts as heard and won't play; the reply playing finishes.
**Clear played**: clears every reply you've already heard. The same button waits at the very bottom of the list whenever there are played replies ("Clear 12 played replies"), on the Mac and the iPhone.
**Delete all**: deletes everything, played and waiting.
**Settings…**: the Settings window.

The default is One list and Newest reply, a flat list with the newest reply next. That's the right setting when one session is talking to you.

**When several sessions run at once, switch to By session and Oldest reply.** Each session's replies are a sequence: one agent lands, then another, and reply eight only makes sense if you heard reply one. Flat and newest first plays that story backwards with another project's replies dropped into the middle. Grouped by session, each session plays as one run in the order it happened, one session at a time, and a new reply extends its own session's run instead of jumping the queue.

Session headers show the session name, how many replies you haven't heard and how many there are, so you know how much of a session's story is left.

## Plain text knobs

The Settings window writes plain files in `~/.claude/`, so shell edits and the GUI stay in sync. You never have to touch these, but they're there.

| File | What it does |
| --- | --- |
| `speak-off` | Exists = nothing is rendered at all. A hard kill from the shell. |
| `speak-quit` | Exists = the app was quit with its Quit command, so replies stay silent and nothing reopens it. Opening SpeakySpeak yourself deletes it. |
| `speak-name-first` | Exists = every reply opens with its session name. Settings ▸ Speech ▸ Say the session name first. |
| `speak-headless` | Exists = `claude -p` and Agent SDK runs are read aloud too (they are quiet by default). No Settings switch: `touch` it if an app you chat in runs Claude that way. |
| `SPEAKYSPEAK_QUIET=1` (an environment variable, not a file) | Set in a process, the hook exits at once for that Claude Code run only, whatever kind of run it is. Scripted `claude -p` runs are already quiet, so this is for the rare job that starts an ordinary interactive session. |
| `speak-when` | `end`, `substantial`, or `all`. Absent means `end`. |
| `speak-min-words` | Word threshold for `substantial` mode. Default 15. |
| `speak-engine` | `kokoro` or `say`. Absent picks Kokoro when it's installed. |
| `speak-voice-kokoro` | Kokoro voice name. Default `bf_lily`. |
| `speak-voice` | macOS voice name. Absent probes for the best installed one. |
| `speak-rate` | Words per minute for macOS voices. |
| `speak-peer` | The other Mac's Tailscale IP, so the two Macs take turns on one pair of AirPods. |
| `speak-phone` | Your iPhone's Tailscale IP, for the iPhone app (in testing). Absent means the app never listens for a phone. |
| `speak-prompt-chime` | Path to a sound file played when Claude is waiting on you. Absent means the macOS Hero sound. |
| `speak-lead-in` | Seconds of silence before speech when the app has been quiet a while, so shared AirPods finish switching to this Mac before the first word. Default 1.2. Set `0` to turn it off. |

## Changing it yourself

The whole thing is a few shell scripts and one Swift file, and asking your Claude to change it (what gets read, how it sounds, when it speaks) is the intended way to customize it. Two rules keep your changes through updates:

- **Try a knob first.** Most wishes are a file above or a Settings row, and those survive everything.
- **Change the clone, not the installed copy, and commit.** Edit the files in the folder you installed from, commit there, and run `./install.sh`. The files in `~/.claude/hooks/` are overwritten on every update (an edited one is kept aside as `.mine-<date>`, but it stops running).

When an update arrives, your commits and uncommitted edits are carried over on top of it. If a change of yours and the update touch the same lines, the update stops, leaves your copy exactly as it was, and Settings ▸ About gives you a prompt that has your Claude merge the two.

## When something seems wrong

Run `scripts/doctor.sh` in the folder you installed from: it checks everything a machine can check and prints the fix for each problem. Logs live in `/tmp/claude-speech/`: `hook.log` for rendering, `deck.log` for the app.

- **Nothing is spoken.** If SpeakySpeak isn't in the menu bar, it was quit: open it again (Spotlight, or Finder ▸ your Applications folder). Check `~/.claude/speak-off` doesn't exist, then check the full deck isn't muted, then look at `hook.log`.
- **The player is gone.** Click the Sy in the menu bar. If it should come back by itself with each reply, open Settings (right-click the Sy ▸ Settings…) and set **Mini player comes up** to With each reply.
- **A reply paused by itself, or replies wait and nothing plays.** Another app has the microphone on. Hover the Sy to see which one, press play to hear replies anyway, or turn off Settings ▸ Speech ▸ Pause while you dictate. `deck.log` says "microphone on" with the app's name. See [When you talk](#when-you-talk).
- **You removed the wrong reply.** Press ⌘Z with the full deck in front.
- **A reply was skipped.** Look for it in `hook.log`. Every spoken reply logs a line.
- **An app you chat in is never read aloud.** If `hook.log` says "scripted run ... not read aloud", the app runs Claude with `claude -p`. Run `touch ~/.claude/speak-headless` to have those runs read too.
- **It reads things you don't want.** Set Read replies back to "When Claude finishes."
- **The voice sounds wrong or slow.** The neural voice may have fallen back to macOS voices. `hook.log` records which engine each reply used. Running `./setup.sh` again in the folder you installed from gets the neural voice back.
- **You want it gone.** `./uninstall.sh` in that folder shows what it would remove; `./uninstall.sh --yes` removes it and leaves your other hooks alone.
- **AirPods clicks stop pausing or skipping, and you hear a short reject chime.** Another app (a dictation app, for example) is using the AirPods microphone. While it is, macOS turns a stem click into a mic mute and may show "Cannot Control Mic with AirPods Pro", so the click never reaches SpeakySpeak. Fix: System Settings ▸ Sound, and under Input pick the Mac's own microphone (for example "MacBook Pro Microphone") instead of the AirPods.

Still stuck, or something's just annoying? Email [hi@speakyspeak.com](mailto:hi@speakyspeak.com). Settings ▸ About ▸ Report an issue has two buttons ("Email" and "Ask Claude") that write the report for you, including one that hands your own Claude Code the job of gathering the logs.

## Feedback: how to reach me and what happens next

I'm Adam, and I made SpeakySpeak. Bugs, ideas, questions, things that just bug you: I want all of it.

**Three ways to reach me:**

- **Email** [hi@speakyspeak.com](mailto:hi@speakyspeak.com). Any address at speakyspeak.com reaches me too.
- **From the app:** Settings ▸ About ▸ Report an issue. **Email** fills in your version, engine and recent log lines for you; **Ask Claude** has your own Claude Code gather the logs and write it.
- **On GitHub:** open an issue at [github.com/radam5000/speakyspeak](https://github.com/radam5000/speakyspeak/issues) if you'd rather it be public.

**What happens next:**

1. Within a couple of minutes you get an automatic "got it" email, so you know it arrived.
2. I read every message myself and will write back if there's anything interesting to tell you.
3. When your fix or idea ships, you hear from me again. If you helped, I'd like to thank you by first name in the credits; say so if you'd rather I didn't.

**Your privacy:** your email address stays in my mailbox and is never published. Only your first name appears, in the credits, and not if you tell me no. When a report becomes a public GitHub issue, it's a paraphrase of the technical part only. The app itself sends nothing; there is no telemetry.
