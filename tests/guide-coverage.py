#!/usr/bin/env python3
# Prints one line per thing GUIDE.md fails to explain: a control a person sets in
# the app (Settings, the Playlist's answers and switch, the ⋯ menu, a reply's
# menu, the menu bar menu), or a ~/.claude knob the hook or the app reads.
# Nothing printed = the guide covers the app. Run from the repo root (verify.sh
# step 7); tests/guide-gate-test.sh proves it catches a planted gap. Why it
# exists: Adam, 2026-10-04, "always make sure it's up to date". Since Version 3
# (12/12) it reads the new app (rebuild/), not the frozen main.swift.
import re
CHOOSE = "rebuild/Sources/Screen/Choose.swift"
PICK = "rebuild/Sources/Screen/Pick.swift"
SKIN = "rebuild/Sources/Screen/Skin.swift"
COMMANDS = "rebuild/Sources/Screen/Commands.swift"
MAC = "rebuild/Mac/App/MacApp.swift"
SHARED = "rebuild/Sources/Screen/SharedSettings.swift"
MENUS = "rebuild/Sources/Screen/Menus.swift"
choose = open(CHOOSE).read()
menus = open(MENUS).read()
mac = open(MAC).read()
guide = open("GUIDE.md").read().lower()

def block(text, head):
    start = text.index(head)
    m = re.compile(r"^(final class|struct|enum|class|extension|#if) ", re.M).search(text, start + 1)
    return text[start:m.start() if m else len(text)]

labels = set()
for text, head in [(menus, "struct SettingsItems: View {"), (menus, "struct RowMenu: View {"), (menus, "struct SelectItem: View {"), (menus, "struct SessionMenu: View {"),
                   (menus, "struct MuteItems: View {"), (menus, "struct AboutPage: View {"), (choose, "struct ListHeader: View {"), (choose, "struct SortSwitch: View {"),
                   (choose, "struct PlaysLine: View {"), (open(PICK).read(), "struct PickedMenu: View {"), (open(PICK).read(), "struct PickedBar: View {")]:
    v = block(text, head)
    # a menu that says its choice: "Look: \(...)"
    labels |= set(re.findall(r'(?:Menu|Button)\("([A-Z][^"\\(:]+): \\\(', v))
    labels |= set(re.findall(r'(?:half|word)\("([^"\\]+)"', v))
    labels |= set(re.findall(r'(?:MenuLine|SwitchLine|ActLine|LineLabel|Label|Link|RemoveItem)\("([^"\\]+)"', v))
    labels |= set(re.findall(r'(?:Toggle|Button|Menu|LabeledContent|Picker|Section)\("([^"\\]+)"', v))
    labels |= set(re.findall(r'Toggle\(isOn:[^)]*\)\s*\{\s*VStack[^}]*?Text\("([^"\\]+)"', v, re.S))
# Settings ▸ Speech ▸ Read replies: speak-when's three answers
labels |= set(re.findall(r'\("(?:end|substantial|all)", "([^"]+)"', open(SHARED).read()))
# what plays: the four answers, and the three only someone who had chosen one still sees
answers = re.findall(r'\(\.\w+, "[^"]+", "([^"]+)"', choose)
assert len(answers) == 7, "Choose.swift's answers have another form now: %s" % answers
labels |= set(answers)
labels |= set(re.findall(r'static let words = "([^"]+)"', choose))
# the looks and the highlights offered in the gear
skin = open(SKIN).read()
for offered in re.findall(r'static let offered: \[\w+\] = \[([^\]]+)\]', skin):
    for case in re.findall(r'\.(\w+)', offered):
        labels |= set(re.findall(r'case \.%s: "([^"]+)"' % case, skin))
labels |= set(re.findall(r'(?:Toggle|Button)\("([^"\\]+)"', block(mac, "struct MenuBarItems: View {")))
# labels that are not something a person sets, with why; empty means every one is
EXEMPT = {
    "Quit SpeakySpeak",       # says what it does
    "Play", "Pause",          # the play button's own words
    "Done",                   # closes About
    "Sort the list",          # By time and By session, for VoiceOver
    "Try again",              # shows only after an update failed, with the reason
    "Replies come from",      # a status line in Settings, not a control
}
for l in sorted(labels - EXEMPT):
    if l.lower() not in guide:
        print("control '%s'" % l)
knobs = set()
for f in ["hooks/speak-reply.sh", "hooks/session-end.sh", "hooks/tts-daemon.py", MAC, SHARED, "rebuild/Sources/Screen/Model.swift", "rebuild/Sources/Screen/ModelList.swift", CHOOSE, MENUS]:
    try:
        t = open(f).read()
    except OSError:
        continue
    knobs |= set(re.findall(r'\.claude/(speak-[a-z0-9-]+)', t))
for k in sorted(knobs):
    if not re.search(re.escape(k) + r'(?![a-z0-9-])', guide):
        print("knob ~/.claude/%s" % k)
