# SpeakySpeak: the full guide

Install instructions are in [INSTALL.md](INSTALL.md). This is the full reference for after it's running: how a reply gets from Claude to your ears, what every control does, and how to set up Claude Code so listening actually works.

- [How SpeakySpeak works](#how-speakyspeak-works)
- [The player](#the-player)
- [The Playlist](#the-playlist)
- [Just reading](#just-reading)
- [A reply's own menu](#a-replys-own-menu)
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
5. **The app plays it.** SpeakySpeak lives in your menu bar (a waveform) and in one window, the player. Replies play one at a time, never over each other, in the order the [Playlist](#the-playlist) says.

**Your iPhone and iPad.** Each reply, its words and its audio, is also saved to your own iCloud, in SpeakySpeak's private space that only your Apple ID can read. That is how the SpeakySpeak app for iPhone and iPad (in public beta: [join it on TestFlight](https://testflight.apple.com/join/mKDku7Kh), on the iPhone or iPad) shows the same replies, and how heard and not heard stay the same on every device. 

**One device has the audio.** Every sound comes from one of your devices, and it stays that one until you move it. The line at the top of the app says which: a green light, "Playing from this Mac", on the device with the audio, and a red one, "Playing from" and its name, on all the others. Play, pause, next, speed, the scrubber and a double tap on a reply do the same thing wherever you press them: they act on the device with the audio. To hear it on the one in your hand, tap **Play audio here**: it goes on from the same word and the other goes quiet. Nothing else ever moves it. The other devices follow along, with the same reply ringed and the same words lit.

**Reading on another device.** On a device without the audio, a tap, a click or the arrow keys show that reply there to read, and the voice goes on where it is; the reply speaking keeps its little sound mark in the list. Double tap it, or press play, to hear it on the device with the audio; tap **Play audio here** to hear it on this one. AirPods, headphones and the lock screen control the device with the audio.

**What to expect away from home.** On the same Wi-Fi a tap acts at once (the iPhone and iPad ask once to find devices on your local network: say Allow). Elsewhere it goes through iCloud and can take from a few seconds to about 20. A device with the audio that goes to sleep says so ("iPhone is asleep"): a tap may still wake it. If it's off or out of reach, the line says it can't be reached, and you can open SpeakySpeak on it or tap **Play audio here**. A small message says so when it happens, then fades. Only your own devices join in: each first proves it holds a key kept in your iCloud, so on a cafe's or a hotel's Wi-Fi nobody else can see what plays or change it.

Signed out of iCloud, or with iCloud off for SpeakySpeak, the Mac works exactly the same on its own.

**Updates.** Once a day SpeakySpeak checks whether a new version is out. When one is, the menu bar menu says **Update to Version N…**. It updates the folder you installed from, gets the new app (signed and notarized by Apple), and relaunches in about a minute, keeping any changes you made yourself (see [Changing it yourself](#changing-it-yourself)). A reply you paused stays paused through the relaunch.

What leaves your Mac: the daily update check and the app download (both from GitHub), and your replies to your own private iCloud. The app sends nothing about you or your replies anywhere else. There is no telemetry.

## The player

One window. Open it from the menu bar (**Show the player**). It has two parts, the list of replies and the read-along page, side by side when the window is wide and one at a time when it is narrow.

- **The list**: every reply, newest on top, with its session's name, the time it finished and how long it plays. A filled dot means not heard; a heard reply has a ✓ and fades back. Each session has its own soft colour.
- **The read-along page**: every reply on one page, in the list's order, laid out as Claude wrote it (lists, headings, code), each in its own box. The passage being spoken is lit, and the page follows the voice, on into the next reply when it starts. Scroll it yourself and it stays where you put it for a few seconds, then goes back to the voice.
- **The orange ring** marks the reply playing (or the one you picked), round its row in the list and round its box on the page. When it is out of sight, a soft orange glow at the top or bottom edge says which way it is, and a small orange arrow at the foot points to it (with the list and the page side by side, on the line between them). Click the arrow to go back to it; if its session is folded, the arrow opens it on the way. A folded session whose heading is in sight needs no arrow: the heading stands in for the reply. **Back to what's playing** (in the gear menu) brings everything back to it.
- **Clicking**: click a reply, in the list or anywhere in its box on the page, and the ring moves to it. If something is playing, it plays now; if nothing is, it waits there for you to press play, so you can read in a quiet room. A double-click plays. Click a passage on the page to play from there. Moved by accident? **⌘Z** goes back to where you were.
- **Narrow window**: the list first. Click a reply to open its page. To go back to the list, swipe right with two fingers on the trackpad (on the iPhone and iPad, swipe from the left edge).

**At the foot**, a line and seven buttons:

- **NOW and NEXT** (only when the window is narrow, so the list isn't beside the page): the reply playing, then the ones that play after it, as small pills you can click to play. Slide them sideways to see more; they slide back after 30 seconds. When nothing more will play by itself, the line says why ("Stops after this reply", "Paused. New replies wait until you press play.").
- **The scrubber**: where you are in the reply. Drag or click to move.
- **Speed**: a small dial, the needle straight up at 1×. Click it to pick a speed from 0.75× to 2×.
- **Playlist**: how replies play next. See [The Playlist](#the-playlist).
- **Back 10 seconds** (left of play): the voice goes back 10 seconds in the reply.
- **Play and pause.** When everything has been heard, the player waits and plays the next reply the moment it lands. Pause stays paused: new replies wait, and the player says how many ("3 waiting", at the top of a wide window or in the NEXT line of a narrow one), until you press play. Then the paused reply goes on from its place and the waiting ones follow. A pause from AirPods, headphones or the lock screen works the same, and so does taking your headphones out. A new reply comes in smoothly: the list makes room, it fades in at the top, and it glows for a moment.
- **Next reply** (right of play): skips to the reply that plays next.
- **The Claude button** (Claude's spark): opens the reply's own session in the Claude app (or claude.ai), for sessions with Remote Control on. It turns orange while a reply plays, on this device or the one with the audio, and while the reply picked is on screen.
- **The Playlist** (the up and down arrows): what plays next, which sessions play, and how the list is arranged. See [The Playlist](#the-playlist).
- **The gear**: the app itself: sound, voice, text size and About. See [The gear menu](#the-gear-menu).

Hold a reply anywhere, in the list or on the page (right-click on a Mac), for what you can do with it and its session: [its own menu](#a-replys-own-menu).

When the app opens, nothing speaks by itself until you press play once, so opening it never starts a voice.

## The Playlist

The Playlist button at the foot (the up and down arrows) has everything about which replies play and how the list is arranged. It opens as a short card; a line with an arrow opens its own page, and it all stays open until you tap outside it.

- **What plays next**: the five answers below.
- **Sessions**: which sessions play by themselves. Tap a name to mute it or turn it back on. **Only this** mutes all the others, including sessions you start later, so you can stay with one; the line at the top then says **Only** and its name. **Unmute all sessions** undoes it all. A muted session's replies still come in to read.
- **Group by session**: each session's replies sit together, newest on top as in the plain list, and the session with the newest reply comes first. Each session gets a big heading in its colour, with how many of its replies are new; it stays at the top while you scroll through that session. Tap a heading to fold the session to that one line, and tap again to open it. Older replies, once shown, are grouped the same way. A session you've heard all of starts folded, unless it's the one playing. New replies only and Unheard, oldest first then finish one session's replies, in the order they were written, before starting the next, and Down the list goes down the grouped list.
- **Hide heard replies**: heard replies leave the list (the one playing stays), so the list is only what's still to hear. Down the list then passes them by too.
- **Clear up** (it changes the list on all your devices):
  - **Mark all as heard**: everything waiting counts as heard and won't play; the reply playing finishes.
  - **Clear played replies**: removes every reply you've already heard.
  - **Keep only the newest**: keeps the newest 50, 30, 20, 10 or 5 replies and removes the rest.
  - **Delete all replies**: removes everything, after asking.

**What plays next** has five answers:

| Answer | What it does |
| --- | --- |
| **New replies only** | Plays each new reply when it arrives. Doesn't play older replies you haven't heard; tap one to play it. A reply counts as new if it arrives while the app is open, on whichever device has the audio; ones that came while you were paused wait for play. It stops being new after an hour, when you play a later reply, or when you choose New replies only again. This is the default. |
| **Unheard, newest first** | Plays every reply you haven't heard, newest first, down to the oldest. A reply that arrives while it plays goes next. |
| **Unheard, oldest first** | Plays every reply you haven't heard, oldest first, so a backlog plays in the order it happened. Then plays new replies as they arrive. |
| **Down the list** | Plays the reply you tap, then the one below it, and so on, including ones you've heard. |
| **One reply, then stop** | Plays one reply, then stops. Press play for the next. |

**When your iPhone or iPad has the audio, new replies play there even when you've switched to another app**, for an hour after you leave SpeakySpeak, counted again from each reply. iOS freezes an app you've left, so SpeakySpeak plays silence to stay awake, mixed in so it never stops your music or a call; it uses a little battery. It stops waiting when you come back, when you pause, when you turn **Sound** off, when the audio moves to another device, or after an hour with nothing new. A reply that starts takes the sound like any podcast, locked or not: your music pauses, and AirPods, the lock screen and Control Center pause it. The one exception is right after another app took the sound, for dictation or a call: for a minute after it gives the sound back, a reply plays over that app instead, quietly ducking its sound, so it never cuts off the dictation, and AirPods and Control Center reach it once that minute is up, you lock the phone or you open SpeakySpeak. A reply you pause with AirPods stays on the lock screen, so a squeeze plays it again.

The list is newest on top, whichever answer you pick.

What you're looking at stays where it is. New replies come in above or below it, and nothing on screen moves. The page moves by itself only to keep the words being read aloud in sight. Scroll away from them and it stays where you put it; the orange arrow, a tap on a reply or the play button takes you back. The NOW and NEXT line inside the Playlist shows what will play next with your choice. Your choice is the same on all your devices.

## Just reading

Don't want a voice? Turn **Sound** off, in the gear menu or in the menu bar. Every reply from every session still lands in the list, to read in full, and the line at the top says **Sound off** with a **Turn on** button.

With the sound off, nothing is read aloud by itself and nothing chimes: not when a reply lands, not when a call or dictation ends, not from a media key. Press play on a reply and it reads that one, then goes quiet again. Next reply moves on in silence. It's the same on all your devices, and it stays off until you turn it on.

## A reply's own menu

Touch and hold a reply, in the list or on the page (on a Mac, right-click it):

- **Play**: plays it now, from the start.
- **Play this session**: that session's replies in the order they were written, from its oldest one not heard yet, then stop. Good for catching up on one project.
- **Mute this session** (or **Unmute this session**): a muted session's replies are kept but never play by themselves. If it's speaking, it stops.
- **Mute all other sessions** (or **Unmute all other sessions**): only this session plays, until you unmute the others.
- **Mark as heard** or **Mark as not heard**: a reply marked heard won't play by itself; one marked not heard goes back in line.
- **Copy**: the reply as Claude wrote it, on your clipboard.
- **Open in Claude**: the session in the Claude app, when it has a link.
- **Remove**: takes the reply out of the list, on all your devices.

With Group by session on, hold a session's heading for the same choices for the whole session.

## The gear menu

The gear is for the app itself. What plays and how the list looks are in [the Playlist](#the-playlist).

- **Sound** (a tick when on): turn it off to use SpeakySpeak just for reading. See [Just reading](#just-reading).
- **Text size…**: opens a small panel above the controls, the same on every device: the small **A** for smaller, the big **A** for larger, the size between them to go back to the usual size. It stays open while you try sizes; **Done**, or a tap anywhere else, closes it. On the Mac, ⌘+, ⌘− and ⌘0 do the same from the keyboard. Each device keeps its own text size.
- **Voice**: the voice that reads, by name. Pick one and you hear a few words of it. New replies use it; ones already in the list keep the voice they were read in.
- **Read replies**: when Claude is read.
  - **When Claude finishes**: nothing is read until Claude stops and waits for you.
  - **As it works, skipping short lines**: each step of a long run as it happens, quiet for short lines like "Let me check that."
  - **As it works, every line**: every line as it appears, the short ones too.
- **Pause while you dictate** (a tick when on): on a Mac with the audio, a reply pauses while another app has the microphone on. The iPhone and iPad do this by themselves. See [When you talk](#when-you-talk).
- **About…**: the version and build (**Version**), **Replies on this Mac** (or iPhone, or iPad), **Audio plays from** (the device with the audio), **Report an issue** and the **Privacy policy**.

What you choose on one device is the same on all of them, through your own iCloud. Two things stay with each device: text size, and **Open at login** in the Mac's menu bar menu.

## The menu bar

SpeakySpeak's icon is a waveform in your menu bar. Click it for a short menu: what's playing and from which device (with **Play audio here** when it's another), **Play** or **Pause**, **Next reply**, **Sound**, **Show the player**, **Open at login** (on by default, so SpeakySpeak is there after a restart), **Update to Version N…** when one is out, and **Quit SpeakySpeak**.

Quit means quit: after Quit SpeakySpeak, replies stay silent and nothing reopens the app until you open it yourself (Spotlight, or your Applications folder). Closing the player's window only hides it; replies still play.

## Keys

With the player in front:

| Key | What it does |
| --- | --- |
| **Space** | Play or pause. |
| **← →** | Back or ahead 10 seconds. |
| **⌘← ⌘→** | The previous or the next reply. |
| **↑ ↓** | Move the ring to the reply above or below; it plays if the voice is going. |
| **⌘Z** | Undo a jump: back to where you were before a click moved the voice. |
| **⌘R** | Check iCloud now for replies from your other devices (it also checks by itself). On the iPhone and iPad, pull the list down. |

## When you talk

Start dictating, or join a call, and SpeakySpeak gets out of the way. When another app turns the microphone on, the reply that is playing pauses and new ones wait. When the microphone goes off, it carries on from two seconds back, so you don't lose the sentence you talked over.

- **The player says who it's waiting for**, for example "Waiting: MacWhisper is using the microphone", at the top of a wide window or at the foot of a narrow one.
- **Pressing play always plays.** That reply then plays to its end, even if the microphone comes and goes.
- **An app that keeps the microphone on all day** (some noise removers and recorders do) holds replies until it lets go. Press play once, or turn off **Pause while you dictate** in the gear menu.

SpeakySpeak never listens. It asks macOS which apps have the microphone on, which needs no microphone permission and records nothing.

## Plain text knobs

These files in `~/.claude/` change what is read and how it sounds. Create one with `touch ~/.claude/speak-name-first`, set one with `echo af_heart > ~/.claude/speak-voice-kokoro`, and remove one with `rm` to go back to the default. Or ask your Claude to do it. The next reply uses the new setting. On each Mac, the gear menu's Voice and Read replies are two of these files (`speak-voice-kokoro` and `speak-when`), so a change made either way shows in both, and on your other devices.

| File | What it does |
| --- | --- |
| `speak-when` | When Claude is read. `end` (the default): once Claude finishes and waits for you. `substantial`: each step of a long run as it works, skipping short lines like "Let me check that". `all`: every line as it works. |
| `speak-min-words` | The word count a line needs to be read in `substantial` mode. Default 15. |
| `speak-skip-peers` | If this file exists, a turn another Claude session started (a cross-session message or idle notice, with nothing you typed) is not read aloud; a line in the hook log says so. Off when absent. |
| `speak-voice-kokoro` | The neural voice. Default `bf_lily`. The voices are listed in Kokoro's VOICES.md on Hugging Face (`af_heart`, `am_michael`, `bm_george` and the rest). |
| `speak-engine` | `kokoro` or `say`. Absent picks Kokoro when it's installed. |
| `speak-voice` | The macOS voice, when Kokoro isn't used. Absent picks the best one installed. |
| `speak-rate` | Words per minute for the macOS voice. |
| `speak-name-first` | Exists = every reply opens with its session name (the `/rename` name, or the folder), so several sessions speaking in a row are easy to tell apart. |
| `speak-prompt-chime` | Path to a sound file played when Claude is waiting on you. Absent means the macOS Hero sound. |
| `speak-sound-off` | Exists = Sound is off in the app, so the waiting-on-you chime stays quiet too. The app makes and deletes it; use the Sound switch instead. |
| `speak-off` | Exists = nothing is rendered at all. A hard off switch: replies don't reach the list either. |
| `speak-quit` | Exists = the app was quit with Quit SpeakySpeak, so replies stay silent and nothing reopens it. Opening SpeakySpeak yourself deletes it. |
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

**Coming back to a pile of replies?** Pick **Unheard, oldest first** in the Playlist and they play oldest first, in the order they happened. Or right-click a reply and choose **Play this session** to hear one project's story from where you left it.

**Clear the list before you walk away.** Once you've read everything, **the Playlist ▸ Clear up ▸ Clear played replies** (or **Mark all as heard**), and every reply you hear after that is news, not backlog.

## Changing it yourself

The hooks are a few shell scripts and a small Python helper, and asking your Claude to change them (what gets read, how it sounds, when it speaks) is the intended way to customize it. The app itself comes signed by me, so that iCloud works. Two rules keep your changes through updates:

- **Try a knob first.** Most wishes are a file above, and those survive everything.
- **Change the clone, not the installed copy, and commit.** Edit the files in the folder you installed from, commit there, and run `./install.sh`. The files in `~/.claude/hooks/` are overwritten on every update (an edited one is kept aside as `.mine-<date>`, but it stops running).

When an update arrives, your commits and uncommitted edits are carried over on top of it. If a change of yours and the update touch the same lines, the update stops and leaves your copy exactly as it was; ask your Claude to merge the two, then update again.

## When something seems wrong

Run `scripts/doctor.sh` in the folder you installed from: it checks everything a machine can check and prints the fix for each problem. Logs: `/tmp/claude-speech/hook.log` for rendering, `~/Library/Logs/SpeakySpeak/new.log` for the app.

- **Nothing is spoken.** If the waveform isn't in the menu bar, the app was quit: open it again (Spotlight, or your Applications folder). Check `~/.claude/speak-off` doesn't exist, that **Sound** is ticked in the menu bar menu, and that the player isn't paused. Then look at `hook.log`.
- **Replies wait and nothing plays.** Press play once: after the app opens, nothing speaks until you do. If the foot says "Waiting: … is using the microphone", another app has the microphone on; press play to hear replies anyway, or turn off **Pause while you dictate** in the gear menu. See [When you talk](#when-you-talk).
- **The player is gone.** Click the waveform in the menu bar, then **Show the player**.
- **You clicked the wrong reply.** Press ⌘Z to go back to where you were.
- **A reply was skipped.** Look for it in `hook.log`. Every spoken reply logs a line.
- **An app you chat in is never read aloud.** If `hook.log` says "scripted run ... not read aloud", the app runs Claude with `claude -p`. Run `touch ~/.claude/speak-headless` to have those runs read too.
- **It reads things you don't want.** `rm ~/.claude/speak-when` goes back to reading only when Claude finishes.
- **The voice sounds wrong or slow.** The neural voice may have fallen back to the macOS voice. `hook.log` records which engine each reply used. Running `./setup.sh` again in the folder you installed from gets the neural voice back.
- **Replies don't reach your iPhone or iPad.** Both need to be signed in to the same Apple ID as the Mac, with iCloud on. Press ⌘R on the Mac, or pull the list down on the iPhone or iPad, to check now.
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
