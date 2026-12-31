# SpeakySpeak: the full guide

Install instructions are in [INSTALL.md](INSTALL.md). This is the full reference for after it's running: how a reply gets from Claude to your ears, what every control does, and how to set up Claude Code so listening actually works.

- [How SpeakySpeak works](#how-speakyspeak-works)
- [The player](#the-player)
- [The list](#the-list)
- [What plays](#what-plays)
- [Just reading](#just-reading)
- [A reply's own menu](#a-replys-own-menu)
- [Several replies at once](#several-replies-at-once)
- [The gear menu](#the-gear-menu)
- [The menu bar](#the-menu-bar)
- [Keys](#keys)
- [When you talk](#when-you-talk)
- [Plain text knobs](#plain-text-knobs)
- [Timestamps in your replies](#timestamps-in-your-replies)
- [A suggested way to work](#a-suggested-way-to-work)
- [Changing it yourself](#changing-it-yourself)
- [When something seems wrong](#when-something-seems-wrong)
- [Feedback: how to reach me and what happens next](#feedback-how-to-reach-me-and-what-happens-next)

## How SpeakySpeak works

The whole trip, from Claude finishing a reply to you hearing it:

1. **Claude Code finishes a reply.** Claude Code runs a small script at that moment, a Stop hook that the install put in `~/.claude/hooks/speak-reply.sh`. If you choose to hear Claude as it works (`speak-when`, below), it also runs after each tool call, so long runs are read as they happen. When Claude is waiting on you (a permission question, say), it plays a chime and queues "Waiting on you in" plus the session name.
2. **The hook picks the words.** It reads the session's transcript and takes everything Claude wrote since your last message, so a reply split around a tool call is read in one piece and nothing is read twice.
3. **It cleans them up for listening.** Code blocks are dropped, except text Claude hands you to paste (a block under a `===== PASTE THIS =====` line): that is read after "Paste this:", unless it is a command. Links read as their text, bare web addresses as "link", file paths as just the file name, slash commands as words ("code review"), arrows as "to", and emoji and markdown symbols disappear. The reply opens with the time it finished, and with the session name too if you turn that on.
4. **Your Mac turns it into audio.** With the Kokoro neural voice installed, a small always-on helper renders it in about half a second; otherwise the macOS voice reads it. The audio is evened out to normal speech loudness. Rendering happens on your Mac.
5. **The app plays it.** SpeakySpeak lives in your menu bar (a waveform) and in one window, the player. Replies play one at a time, never over each other, in the order you choose under [What plays](#what-plays).

**Your iPhone and iPad.** Each reply, its words and its audio, is also saved to your own iCloud, in SpeakySpeak's private space that only your Apple Account can read. That is how the SpeakySpeak app for iPhone and iPad (in public beta: [join it on TestFlight](https://testflight.apple.com/join/mKDku7Kh), on the iPhone or iPad) shows the same replies, and how heard and not heard stay the same on every device.

**One device has the audio.** Every sound comes from one of your devices, and it stays that one until you move it. The line at the top of the app says which: a green light and "On this Mac" on the device with the audio, a red light and that device's name on all the others. Play, pause, next, speed, the scrubber and a double tap on a reply do the same thing wherever you press them: they act on the device with the audio. To hear it on the one in your hand, tap **Play audio here**: it goes on from the same word and the other goes quiet. Nothing else ever moves it. The other devices follow along, with the same reply ringed and the same words lit.

**Reading on another device.** On a device without the audio, a tap, a click or the arrow keys show that reply there to read, and the voice goes on where it is; the reply speaking keeps its little sound mark in the list. Double tap it, or press play, to hear it on the device with the audio; tap **Play audio here** to hear it on this one. AirPods, headphones and the lock screen control the device with the audio.

**What to expect away from home.** On the same Wi-Fi a tap acts at once (the iPhone and iPad ask once to find devices on your local network: say Allow). Elsewhere it goes through iCloud and can take from a few seconds to about 20. A device with the audio that goes to sleep says so: a tap may still wake it. If it's off or out of reach, the line says it can't be reached, and you can open SpeakySpeak on it or tap **Play audio here**. A small message says so when it happens, then fades. Only your own devices join in: each first proves it holds a key kept in your iCloud, so on a cafe's or a hotel's Wi-Fi nobody else can see what plays or change it.

Signed out of iCloud, or with iCloud off for SpeakySpeak, the Mac works exactly the same on its own.

**Updates.** Once a day SpeakySpeak checks whether a new version is out. When one is, the menu bar menu says **Update to Version N…**. It updates the folder you installed from, gets the new app (signed and notarized by Apple), and relaunches in about a minute, keeping any changes you made yourself (see [Changing it yourself](#changing-it-yourself)). The reply you were on is still there after the relaunch, at the same place.

**Different versions on your devices** are fine. A Mac on this version and an iPhone still on the one before share the same replies, marks and settings; update each when it suits you.

What leaves your Mac: the daily update check and the app download (both from GitHub), and your replies to your own private iCloud. The app sends nothing about you or your replies anywhere else. There is no telemetry.

## The player

One window. Open it from the menu bar (**Show the player**). It has the list of replies on the left and the page on the right, side by side when the window is wide and one at a time when it is narrow.

- **The line at the top** always says what the player is doing: **Reading** and the session's name, **Waiting for a new reply**, **Paused**, or why it waits. Click it to go to the words being read, from wherever you are; **⌘L** does the same. The voice carries on as it was.
- **A new reply says so.** The line at the top lights up with its session's name, a soft chime sounds, and a white button counts the ones waiting (**2 new**). Click the button to go to them. Nothing you're reading moves.
- **The page**: every reply in full, in the list's order, laid out as Claude wrote it (lists, headings, tables, code). The passage being spoken is lit, and the page follows the voice, on into the next reply when it starts. A table lights up row by row; where its columns don't fit, on an iPhone say, each row becomes a short block.
- **The orange ring** marks the reply being read, or the one you picked, in the list and on the page. When it is out of sight, a soft orange glow and a small arrow say which way it is. Click the arrow to go back to it.
- **Clicking**: click a reply in the list to read it. If another one is being read aloud, the voice carries on, and that reply's row keeps the little sound mark. **Double-click** a reply to hear it, or press **Return**. With nothing playing, the reply you click also waits for you to press play. On the page, click a passage to play from there. To go back to the words being read, press **⌘L** or click **Reading** at the top. Moved the voice by accident? **⌘Z** goes back to where you were.
- **Narrow window**: the list first. Click a reply to open its page, and **Replies** at the top left goes back to the list (or swipe right with two fingers; on the iPhone and iPad, swipe from the left edge).

What you're looking at stays where it is. New replies come in above or below it, and nothing on screen jumps. The page moves by itself only to keep up with the voice. Scroll away from the words being read, or click another reply to read it, and it stays where you put it, until you click the arrow or the line at the top. When the voice begins the next reply, the page goes there too, once you have left it alone for 10 seconds, or 30 after a click.

**The buttons at the bottom**, the same on every device:

- **The line over them** is the reply being read: drag or click to move in it.
- **Speed**: a small dial, the needle straight up at 1×. Click it for 0.75× to 2×.
- **Back 10 seconds**.
- **Play and pause.** Filled orange: a reply is being read. An orange ring: nothing is being read, and the next new reply starts by itself. Gray: it stays quiet until you press play. Pause stays paused: new replies wait, and the line at the top says how many.
- **Next reply**: skips to the one that plays next.
- **The Claude button** (Claude's spark): opens the reply's own session in the Claude app or on claude.ai, for sessions with Remote Control on.

**New replies start by themselves** is a switch that shows while nothing is being read. Say you paused, and there are five replies you don't need right now. Turn it on and it stays quiet until the next new reply comes in, reads that one, and leaves the older ones for later. Press play to hear those.

When the app opens, nothing speaks by itself until you press play once. The reply you were on is still under the play button, at the same place.

## The list

Newest on top, each with its session's name and the time. A dot means not heard yet. A number says it plays by itself, and in which order. A reply you've heard has a ✓ and fades back. Each session has its own soft color. The newest 50 are in the list; older ones are behind a line at its end ("38 older replies", **Show**). Sorted by session, Show puts them in with their sessions, and a session with only older replies gets a row below the rest. Older replies never start by themselves. Replies are kept for 7 days, then deleted from all your devices and your iCloud.

**Over the list:**

- **By time** or **By session**. By session, the list has one line for each session, with how many of its replies are new, and the page shows one session at a time, with the ones before and after it as a name to click. Replies you've heard are down to two lines there; click one to see all of it.
- **⋯** is for the whole list:
  - **Hide heard replies**: the list is only what's still to hear. The ⋯ turns orange, and a line at the end of the list says how many are hidden, with **Show**.
  - **Select replies**: see [Several replies at once](#several-replies-at-once).
  - **Mark all as heard**: nothing that's waiting will play.
  - **Remove heard replies**: removes every reply you've heard, except one being read. It says how many.
  - **Delete all replies…**: removes everything on all your devices, after asking.

Whatever you remove, a line says how many went, with **Undo** beside it for 8 seconds (⌘Z on a Mac), or 30 with VoiceOver on. Your other devices follow once that time is over.

## What plays

Under the list, **Plays** says what plays by itself. Click it to choose. Your choice is the same on all your devices.

| Answer | What it does |
| --- | --- |
| **All new replies** | Reads everything you haven't heard, newest first, then each new reply as it comes in. This is what a new install starts with. |
| **Only the latest reply** | Reads each new reply as it comes in. If a few pile up while you're away or listening, it reads the newest and leaves the others unheard in the list. |
| **The whole list** | Starts at the reply you pick and goes down the list, heard or not. |
| **One reply, again and again** | Repeats the reply you're on until you pick another. |

If you chose something else in an earlier version (**New replies only**, **Unheard, oldest first** or **One reply, then stop**), it still works and stays in the menu until you choose one of the four.

If you muted any sessions, the line says so, and **Unmute all sessions** is in the same menu. To mute one, right-click a reply: see [A reply's own menu](#a-replys-own-menu).

**On the iPhone and iPad**, new replies are read even when you've switched to another app, for an hour after you leave SpeakySpeak, counted again from each reply. iOS freezes an app you've left, so SpeakySpeak plays silence to stay awake, which uses a little battery. It stops when you pause, turn **Sound** off or move the audio to another device.

- **A reply interrupts music, podcasts and videos.** They go on afterwards if their app does that.
- **It never interrupts a phone call.** A reply that comes in during a call waits until it's over.
- **After you dictate**, the reply that was interrupted goes on by itself, and a new one starts a few seconds later.
- **When your headphones come out**, it goes quiet and stays quiet, with no chime either, until you press play.

## Just reading

Don't want a voice? Turn **Sound** off, in the gear menu or in the menu bar. Every reply from every session still lands in the list, to read in full, and the line at the top says **Sound is off**.

With the sound off, nothing is read aloud by itself and nothing chimes: not when a reply lands, not when a call or dictation ends, not from a media key. Press play on a reply and it reads that one, then goes quiet again. Next reply moves on in silence. It's the same on all your devices, and it stays off until you turn it on. Turning it on starts nothing by itself: the line at the top says how many replies are waiting, and play reads them.

## A reply's own menu

Touch and hold a reply, in the list or on the page (on a Mac, right-click it):

- **Play**: plays it now, from the start.
- **Play this session**: that session's replies in the order they were written, from its oldest one not heard yet, then stop. Good for catching up on one project.
- **Mute this session** (or **Unmute this session**): a muted session's replies are kept but never play by themselves. If it's speaking, it stops. A mute goes by the session's name, so it holds when you start Claude again in the same folder.
- **Mute all other sessions** (or **Unmute all other sessions**): only this session plays, until you unmute the others.
- **Mark as heard** or **Mark as not heard**: a reply marked heard won't play by itself; one marked not heard can play again.
- **Copy**: the reply as Claude wrote it, on your clipboard.
- **Open in Claude**: the session in the Claude app, when it has a link.
- **Select** (iPhone and iPad): start [selecting several](#several-replies-at-once), with this one.
- **Remove this reply**: takes it out of the list, on all your devices. If it was being read, the voice goes on with the next one.
- **Remove more**: clean up around this reply. Each choice says how many replies go.
  - **Remove heard replies from this session**: the ones you haven't heard stay, and so does one being read aloud.
  - **Remove older replies from this session**: this reply and any newer ones stay.
  - **Remove all replies from this session**: this one too. The session's next reply comes in as usual.
  - **Remove all replies from other sessions**: only this session is left.
  - **Remove everything older than this**: from every session, except one being read. This reply and the newer ones stay.

**Undo** shows for 8 seconds after any of these.

With the list **By session**, right-click a session's line for the same choices for the whole session, with **Mark this session as heard**.

## Several replies at once

- **On a Mac**, or an iPad with a keyboard: click one reply, then **Shift**-click another, and everything between them is selected. **⌘**-click adds or takes out one. **⌘A** selects them all.
- **By touch**: hold a reply and tap **Select**, or tap **⋯** over the list and then **Select replies**. Then tap each one.

Right-click the selection, or click **3 selected** under the list: **Mark as heard**, **Mark as not heard**, **Copy**, mute their sessions, **Mute all other sessions**, or remove them. **Delete** removes them too, and **Undo** brings them back. **Done** or **Esc** lets go. The voice goes on meanwhile. With the list By session you select whole sessions.

## The gear menu

The gear, beside **Plays**, is for the app itself.

- **Sound** (a tick when on): turn it off to use SpeakySpeak just for reading. See [Just reading](#just-reading).
- **Text size…**: opens a small panel above the controls, the same on every device: the small **A** for smaller, the big **A** for larger, the size between them to go back to the usual size. It stays open while you try sizes; **Done**, or a tap anywhere else, closes it. On a Mac, ⌘+, ⌘− and ⌘0 do the same.
- **Voice**: the voice that reads, by name. Pick one and you hear a few words of it. New replies use it; ones already in the list keep the voice they were read in. Without the neural voice (an Intel Mac, say) it says **macOS voice** and there is nothing to pick; `speak-voice` [below](#plain-text-knobs) sets that one.
- **Read replies**: when Claude is read.
  - **When Claude finishes**: nothing is read until Claude stops and waits for you.
  - **As it works, skipping short lines**: each step of a long run as it happens, quiet for short lines like "Let me check that."
  - **As it works, every line**: every line as it appears, the short ones too.
- **Pause while you dictate** (a tick when on): on a Mac with the audio, a reply pauses while another app has the microphone on. The iPhone and iPad do this by themselves. See [When you talk](#when-you-talk).
- **Look**: **Plain**, **Glass** or **Book page**.
- **Highlight**: **The whole passage** being read is lit, or it lights up **Word by word**.
- **About…**: the version and build (**Version**), **Replies on this Mac** (or iPhone, or iPad), **Audio plays from** (the device with the audio), **Report an issue** and the **Privacy policy**.

What you choose on one device is the same on all of them, through your own iCloud. These stay with each device: text size, Look, Highlight, and **Open at login** in the Mac's menu bar menu.

## The menu bar

SpeakySpeak's icon is a waveform in your menu bar. Click it for a short menu: what the player is doing (click that line to go to the words being read), **Play audio here** when another device has the audio, **Play** or **Pause**, **Next reply**, **New replies start by themselves** while nothing is being read, **Sound**, **Show the player**, **Open at login** (on by default, so SpeakySpeak is there after a restart), **Update to Version N…** when one is out, and **Quit SpeakySpeak**.

Quit means quit: after Quit SpeakySpeak, replies stay silent and nothing reopens the app until you open it yourself (Spotlight, or the Applications folder inside your home folder). Closing the player's window only hides it; replies still play.

## Keys

With the player in front:

| Key | What it does |
| --- | --- |
| **Space** | Play or pause. |
| **← →** | Back or ahead 10 seconds. |
| **⌘← ⌘→** | The previous or the next reply. |
| **↑ ↓** | Show the reply above or below. The voice carries on. |
| **Return** | Play the reply shown. |
| **⌘L** | Go to the words being read, from wherever you are. |
| **Shift-click**, **⌘-click** | Select everything up to that reply, or one more. |
| **⌘A**, **⌘C**, **Delete** | Select all replies; copy or remove the selected ones. |
| **Esc** | Let go of the selected replies, or close what's open. In a narrow window, back to the list. |
| **⌘Z** | Bring back replies you just removed, while Undo shows. Otherwise undo a jump: back to where you were before a click moved the voice. |
| **⌘R** | Check iCloud now for replies from your other devices (it also checks by itself). On the iPhone and iPad, pull the list down. |

## When you talk

Start dictating, or join a call, and SpeakySpeak gets out of the way. When another app turns the microphone on, the reply that is playing pauses and new ones wait. When the microphone goes off, it carries on from two seconds back, so you don't lose the sentence you talked over.

- **The line at the top says who it's waiting for**, for example "Waiting for the microphone" and "MacWhisper has it".
- **Pressing play always plays**, even with the microphone on. The next time an app turns the microphone on, the reply pauses again.
- **An app that keeps the microphone on all day** (some noise removers and recorders do) holds replies until it lets go. Press play once, or turn off **Pause while you dictate** in the gear menu.

SpeakySpeak never listens. It asks macOS which apps have the microphone on, which needs no microphone permission and records nothing.

## Plain text knobs

These files in `~/.claude/` change what is read and how it sounds. Create one with `touch ~/.claude/speak-name-first`, set one with `echo af_heart > ~/.claude/speak-voice-kokoro`, and remove one with `rm` to go back to the default. Or ask your Claude to do it. The next reply uses the new setting. On each Mac, the gear menu's Voice and Read replies are two of these files (`speak-voice-kokoro` and `speak-when`), so a change made either way shows in both, and on your other devices.

| File | What it does |
| --- | --- |
| `speak-when` | When Claude is read. `end` (the default): once Claude finishes and waits for you. `substantial`: each step of a long run as it works, skipping short lines like "Let me check that". `all`: every line as it works. |
| `speak-min-words` | The word count a line needs to be read in `substantial` mode. Default 15. |
| `speak-skip-peers` | If this file exists, a turn another Claude session started (a cross-session message or idle notice, with nothing you typed) is not read aloud; a line in the hook log says so. Off when absent. |
| `speak-words.json` | Your own words that the neural voice says wrong, with the sounds it should make: `{"Kyiv": "kˈiɪv"}`. The sounds are Kokoro's own signs; your Claude can write them for you. |
| `speak-voice-kokoro` | The neural voice. Default `bf_lily`. The voices are listed in Kokoro's VOICES.md on Hugging Face (`af_heart`, `am_michael`, `bm_george` and the rest). |
| `speak-engine` | `kokoro` or `say`. Absent picks Kokoro when it's installed. |
| `speak-voice` | The macOS voice, when Kokoro isn't used. Absent picks the best one installed. |
| `speak-rate` | Words per minute for the macOS voice. |
| `speak-name-first` | Exists = every reply opens with its session name (the `/rename` name, or the folder), so several sessions speaking in a row are easy to tell apart. |
| `speak-prompt-chime` | Path to a sound file played when Claude is waiting on you. Absent means the macOS Hero sound. |
| `speak-sound-off` | Exists = Sound is off in the app, so the waiting-on-you chime stays quiet too. The app makes and deletes it; use the Sound switch instead. |
| `speak-off` | Exists = nothing is rendered at all. A hard off switch: replies don't reach the list either. |
| `speak-quit` | Exists = the app was quit with Quit SpeakySpeak, so replies stay silent and nothing reopens it. Opening SpeakySpeak yourself deletes it. |
| `speak-next` | Only there with a test version of SpeakySpeak beside the regular one: while the regular one is quit, replies go to the test version. That app makes and deletes the file itself. |
| `speak-headless` | Exists = `claude -p` and Agent SDK runs are read aloud too (they are quiet by default). |
| `SPEAKYSPEAK_QUIET=1` (an environment variable, not a file) | Set in a process, the hook stays quiet for that Claude Code run only. |

## Timestamps in your replies

If you run more than one Claude Code session, replies pile up while you're away. Ten minutes later you're listening to a queue and every reply sounds equally current, when some of them are half an hour old.

SpeakySpeak does this for you: every spoken reply opens with the time it finished, "three forty-two p m", so a backlog is legible by ear. The same time shows in the list, with how long the reply plays; it is not printed again in the reply's text. Nothing to set up.

If you added the old `CLAUDE.md` rule that had Claude open each reply with `[H:MM am/pm]`, you can take it out. It still works (a reply that already opens with a time is not stamped twice), it just costs Claude a `date` call every reply.

Claude Code's own `showMessageTimestamps` setting puts times in the terminal too; its display is gated server side, so it may show nothing for your account yet.

`showTurnDuration` is a separate setting that does work, and it pairs well: the start time plus "Cooked for 4m 12s" tells you when the answer actually landed.

## A suggested way to work

None of this is required. One session works fine on its own. This is the setup that made SpeakySpeak worth building.

**A window per project, each its own colour.** When you hear a reply, you already know which window to look at. This is how I run it in iTerm2, and your Claude can set it up for you (INSTALL.md offers it once at the end of the install). Four settings make the whole title bar take the colour, with nothing grey left over; set them once, then right-click any window's title bar and pick a colour dot. New windows open uncoloured.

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

**Name your sessions.** `/rename newsletter` gives that session a name, and the player uses it instead of the folder name. Worth doing when two sessions live in the same repo.

**Hear which session is talking.** `touch ~/.claude/speak-name-first` and every reply opens with its session name, so when several sessions speak in a row you know which project each one is about without looking.

**Start long runs, then walk away.** `echo substantial > ~/.claude/speak-when` and you'll hear the steps that matter without hearing "Let me check that."

**Coming back to a pile of replies?** With **All new replies** you hear the newest first. To hear one project's story in the order it happened, right-click one of its replies and choose **Play this session**.

**Need only what comes next?** Turn on **New replies start by themselves** while it's paused. The pile stays for later.

**Clear the list before you walk away.** Once you've read everything, choose **⋯ ▸ Mark all as heard** (or **Remove heard replies**), and every reply you hear after that is news, not backlog.

## Changing it yourself

The hooks are a few shell scripts and a small Python helper, and asking your Claude to change them (what gets read, how it sounds, when it speaks) is the intended way to customize it. The app itself comes signed by me, so that iCloud works. Two rules keep your changes through updates:

- **Try a knob first.** Most wishes are a file above, and those survive everything.
- **Change the clone, not the installed copy, and commit.** Edit the files in the folder you installed from, commit there, and run `./install.sh`. The files in `~/.claude/hooks/` are overwritten on every update (an edited one is kept aside as `.mine-<date>`, but it stops running).

When an update arrives, your commits and uncommitted edits are carried over on top of it. If a change of yours and the update touch the same lines, the update stops and leaves your copy exactly as it was; ask your Claude to merge the two, then update again.

## When something seems wrong

Run `scripts/doctor.sh` in the folder you installed from: it checks everything a machine can check and prints the fix for each problem. Logs: `/tmp/claude-speech/hook.log` for rendering, `~/Library/Logs/SpeakySpeak/new.log` for the app.

- **Nothing is spoken.** If the waveform isn't in the menu bar, the app was quit: open it again (Spotlight, or the Applications folder inside your home folder). Check `~/.claude/speak-off` doesn't exist, that **Sound** is ticked in the menu bar menu, and that the player isn't paused. Then look at `hook.log`.
- **Replies wait and nothing plays.** Press play once: after the app opens, nothing speaks until you do. If the line at the top says "Waiting for the microphone", another app has it on; press play to hear replies anyway, or turn off **Pause while you dictate** in the gear menu. See [When you talk](#when-you-talk).
- **The player is gone.** Click the waveform in the menu bar, then **Show the player**.
- **You lost your place.** Press ⌘L, or click the line at the top.
- **You clicked the wrong reply.** Press ⌘Z to go back to where you were.
- **A reply was skipped.** Look for it in `hook.log`. Every spoken reply logs a line.
- **An app you chat in is never read aloud.** If `hook.log` says "scripted run ... not read aloud", the app runs Claude with `claude -p`. Run `touch ~/.claude/speak-headless` to have those runs read too.
- **It reads things you don't want.** `rm ~/.claude/speak-when` goes back to reading only when Claude finishes.
- **The voice sounds wrong or slow.** The neural voice may have fallen back to the macOS voice. `hook.log` records which engine each reply used. Running `./setup.sh` again in the folder you installed from gets the neural voice back.
- **Replies don't reach your iPhone or iPad.** Both need to be signed in to the same Apple Account as the Mac, with iCloud on. Press ⌘R on the Mac, or pull the list down on the iPhone or iPad, to check now.
- **AirPods clicks stop pausing or skipping, and you hear a short reject chime.** Another app (a dictation app, for example) is using the AirPods microphone. While it is, macOS turns a stem click into a mic mute, so the click never reaches SpeakySpeak. Fix: System Settings ▸ Sound, and under Input pick the Mac's own microphone instead of the AirPods.
- **You want it gone.** `./uninstall.sh` in that folder shows what it would remove; `./uninstall.sh --yes` removes it and leaves your other hooks alone.

Still stuck, or something's just annoying? Email [hi@speakyspeak.com](mailto:hi@speakyspeak.com), or use the gear ▸ About ▸ Report an issue, which fills in your version for you.

## Feedback: how to reach me and what happens next

I'm Adam, and I made SpeakySpeak. Bugs, ideas, questions, things that just bug you: I want all of it.

**Three ways to reach me:**

- **Email** [hi@speakyspeak.com](mailto:hi@speakyspeak.com). Any address at speakyspeak.com reaches me too.
- **From the app:** the gear ▸ About ▸ Report an issue. It opens an email with your version and recent log lines filled in.
- **On GitHub:** open an issue at [github.com/radam5000/speakyspeak](https://github.com/radam5000/speakyspeak/issues) if you'd rather it be public.

**What happens next:**

1. Within a couple of minutes you get an automatic "got it" email, so you know it arrived.
2. I read every message myself and will write back if there's anything interesting to tell you.
3. When your fix or idea ships, you hear from me again. If you helped, I'd like to thank you by first name in the credits; say so if you'd rather I didn't.

**Your privacy:** your email address stays in my mailbox and is never published. Only your first name appears, in the credits, and not if you tell me no. When a report becomes a public GitHub issue, it's a paraphrase of the technical part only. The app itself sends nothing; there is no telemetry.
