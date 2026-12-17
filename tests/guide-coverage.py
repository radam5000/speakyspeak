#!/usr/bin/env python3
# Prints one line per thing GUIDE.md fails to explain: a control a person sets in
# the app (Settings, the Playlist's answers and switch, the ⋯ menu, a reply's
# menu, the menu bar menu), or a ~/.claude knob the hook or the app reads.
# Nothing printed = the guide covers the app. Run from the repo root (verify.sh
# step 7); tests/guide-gate-test.sh proves it catches a planted gap. Why it
# exists: Adam, 2026-10-04, "always make sure it's up to date". Since Version 3
# (12/12) it reads the new app (rebuild/), not the frozen main.swift.
import re
VIEWS = "rebuild/Sources/Screen/Views.swift"
MAC = "rebuild/Mac/App/MacApp.swift"
SHARED = "rebuild/Sources/Screen/SharedSettings.swift"
MENUS = "rebuild/Sources/Screen/Menus.swift"
src = open(VIEWS).read()
menus = open(MENUS).read()
mac = open(MAC).read()
guide = open("GUIDE.md").read().lower()

def block(text, head):
    start = text.index(head)
    m = re.compile(r"^(final class|struct|enum|class|extension|#if) ", re.M).search(text, start + 1)
    return text[start:m.start() if m else len(text)]

labels = set()
for head in ["struct MoreMenu: View {", "struct RowMenu: View {", "struct SessionMenu: View {", "struct MuteItems: View {", "struct PlaylistCard: View {", "struct SessionsPage: View {", "struct AboutPage: View {"]:
    v = block(menus, head)
    labels |= set(re.findall(r'(?:MenuLine|SwitchLine|ActLine|LineLabel|Label|Link)\("([^"\\]+)"', v))
    labels |= set(re.findall(r'(?:Toggle|Button|Menu|LabeledContent|Picker|Section)\("([^"\\]+)"', v))
    labels |= set(re.findall(r'Toggle\(isOn:[^)]*\)\s*\{\s*VStack[^}]*?Text\("([^"\\]+)"', v, re.S))
# Settings ▸ Speech ▸ Read replies: speak-when's three answers
labels |= set(re.findall(r'\("(?:end|substantial|all)", "([^"]+)"', open(SHARED).read()))
# the four answers of How should it play?
labels |= set(re.findall(r'\(\.(?:live|catchUp|straight|one), "([^"]+)"', src))
labels |= set(re.findall(r'(?:Toggle|Button)\("([^"\\]+)"', block(mac, "struct MenuBarItems: View {")))
# labels that are not something a person sets, with why; empty means every one is
EXEMPT = {
    "Quit SpeakySpeak",       # says what it does
    "Play", "Pause",          # the play button's own words
    "Done",                   # closes About
    "Back to Playlist",       # the back arrow, for VoiceOver
    "Try again",              # shows only after an update failed, with the reason
    "Replies come from",      # a status line in Settings, not a control
}
for l in sorted(labels - EXEMPT):
    if l.lower() not in guide:
        print("control '%s'" % l)
knobs = set()
for f in ["hooks/speak-reply.sh", "hooks/session-end.sh", "hooks/tts-daemon.py", VIEWS, MAC, SHARED, "rebuild/Sources/Screen/Model.swift", MENUS]:
    try:
        t = open(f).read()
    except OSError:
        continue
    knobs |= set(re.findall(r'\.claude/(speak-[a-z0-9-]+)', t))
for k in sorted(knobs):
    if not re.search(re.escape(k) + r'(?![a-z0-9-])', guide):
        print("knob ~/.claude/%s" % k)
