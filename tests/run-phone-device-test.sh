#!/bin/bash
# Which device plays, and the play button's waiting (12/7). Adam's iPad and
# iPhone both follow the Mac, and both played when it said "on the phone"; the
# one in a pocket started talking by itself. Launches a demo COPY of the built
# app with only its same Wi-Fi listener (its own key under its own speech root,
# no Tailscale, no iCloud, no sound) and talks to it as two devices, signed as
# the real apps sign:
#
#   one device:   toPhone from the iPhone names the iPhone; from the iPad then,
#                 the iPad, carrying on from where the iPhone said it was
#   stale place:  the iPhone's word about its place is ignored once the iPad has it
#   waiting:      nothing queued, the Mac says it waits for the next reply; its
#                 play button then holds new replies, and again waits
#
#   tests/run-phone-device-test.sh [path/to/SpeakySpeak.app]
set -u
cd "$(dirname "$0")/.."
APP=${1:-SpeakySpeak.app}
ID=com.adamraabe.SpeakySpeak.devicetest
TMP=$(mktemp -d)
cleanup() { [ -n "${PID:-}" ] && kill "$PID" 2>/dev/null; defaults delete "$ID" >/dev/null 2>&1; rm -rf "$TMP"; }
trap cleanup EXIT
[ -x "$APP/Contents/MacOS/SpeakySpeak" ] || { echo "FAIL: no built app at $APP"; exit 1; }
cp -R "$APP" "$TMP/Test.app"
/usr/libexec/PlistBuddy -c "Set CFBundleIdentifier $ID" "$TMP/Test.app/Contents/Info.plist"
codesign --force --deep -s - "$TMP/Test.app" >/dev/null 2>&1
R="$TMP/root"; mkdir -p "$R/queue"
SPEAKYSPEAK_DEMO=lan SPEAKYSPEAK_DEMO_LAN=1 SPEAKYSPEAK_SPEECH_ROOT="$R" \
  "$TMP/Test.app/Contents/MacOS/SpeakySpeak" >/dev/null 2>&1 &
PID=$!
PORT=
for _ in $(seq 1 100); do
  PORT=$(grep -o "same Wi-Fi listener on port [0-9]*" "$R/deck.log" 2>/dev/null | tail -1 | awk '{print $NF}')
  [ -n "$PORT" ] && [ -f "$R/lan-link.json" ] && break
  sleep 0.1
done
[ -n "$PORT" ] || { echo "FAIL: the demo copy did not open its Wi-Fi listener"; cat "$R/deck.log" 2>/dev/null | tail -5; exit 1; }
/usr/bin/python3 - "$PORT" "$R/lan-link.json" <<'PY'
import hashlib, hmac, json, sys, time, urllib.request
port, keyfile = sys.argv[1], sys.argv[2]
key = bytes.fromhex(json.load(open(keyfile))["key"])
fails = 0
def check(ok, what):
    global fails
    print(("  ok    " if ok else "  FAIL  ") + what)
    if not ok: fails += 1
def call(method, target, body=None):
    t = str(time.time())
    sig = hmac.new(key, f"{method} {target} {t}".encode(), hashlib.sha256).hexdigest()
    req = urllib.request.Request(f"http://127.0.0.1:{port}{target}", method=method,
                                 data=json.dumps(body).encode() if body is not None else None,
                                 headers={"X-Speaky-Time": t, "X-Speaky-Auth": sig, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=5) as r:
        return json.loads(r.read() or b"{}")
def cmd(device, name, op, **kw):
    call("POST", "/cmd", dict(op=op, device=device, deviceName=name, **kw))
    time.sleep(0.15)
    return call("GET", "/state")
s = call("GET", "/state")
items = [i["id"] for i in s["items"]]
check(len(items) >= 2, f"the demo deck has replies ({len(items)})")
s = cmd("PHONE-1", "iPhone", "toPhone")
check(s["onPhone"] and s.get("phoneDevice") == "PHONE-1" and s.get("phoneDeviceName") == "iPhone",
      f"play pressed on the iPhone: the sound is on the iPhone ({s.get('phoneDevice')}, {s.get('phoneDeviceName')})")
s = cmd("PHONE-1", "iPhone", "phoneAt", id=items[0], value=12.0, play=True, duration=60.0, rate=1.0)
check(s.get("follows") == items[0], "the Mac follows the iPhone's voice")
s = cmd("PAD-2", "iPad", "toPhone")
check(s.get("phoneDevice") == "PAD-2" and s.get("phoneDeviceName") == "iPad",
      f"play pressed on the iPad: the sound moves to the iPad ({s.get('phoneDevice')})")
r = s.get("resume") or {}
check(r.get("id") == items[0] and r.get("position", 0) >= 12, f"the iPad carries on from the iPhone's place ({r})")
s = cmd("PHONE-1", "iPhone", "phoneAt", id=items[1], value=3.0, play=True, duration=60.0, rate=1.0)
check(s.get("follows") != items[1], f"the iPhone's word after the switch is ignored (follows {s.get('follows')})")
s = cmd("PAD-2", "iPad", "phoneAt", id=items[1], value=3.0, play=True, duration=60.0, rate=1.0)
check(s.get("follows") == items[1], "the iPad's word is followed")
s = cmd("PAD-2", "iPad", "toMac")
check(not s["onPhone"] and s.get("phoneDevice") == "PAD-2", "back on the Mac, it remembers the iPad")
# Keep only the newest from the iPad (12/7): the phone names what goes
s = cmd("PAD-2", "iPad", "keepNewest", ids=[items[-1]], value=1.0)
left = [i["id"] for i in s["items"]]
check(items[-1] not in left and items[0] in left, f"Keep only the newest from the iPad removes what it names ({len(items)} to {len(left)})")
s = cmd("PAD-2", "iPad", "clearAll")
check(s.get("waiting") is True and s.get("holding") is False, f"nothing queued: the Mac waits for the next reply (waiting {s.get('waiting')})")
s = cmd("PAD-2", "iPad", "toggle")
check(s.get("waiting") is False and s.get("holding") is True, "its play button holds new replies")
s = cmd("PAD-2", "iPad", "toggle")
check(s.get("waiting") is True and s.get("holding") is False, "pressed again, it waits for the next reply again")
# Play One or All from the phone's bar (12/7): the Mac keeps it and says it
check(s.get("playOne") is False, f"Play All to start with (playOne {s.get('playOne')})")
s = cmd("PAD-2", "iPad", "playOne", value=True)
check(s.get("playOne") is True, "Play One set on the iPad reaches the Mac")
s = cmd("PHONE-1", "iPhone", "playOne", value=False)
check(s.get("playOne") is False, "Play All set on the iPhone reaches the Mac")
s = cmd("PAD-2", "iPad", "afterReply", value="repeatOne")
check(s.get("afterReply") == "repeatOne" and s.get("playOne") is False, "Repeat one set on the iPad reaches the Mac (12/10)")
s = cmd("PHONE-1", "iPhone", "afterReply", value="newOnly")
check(s.get("afterReply") == "newOnly", "Play only new set on the iPhone reaches the Mac (12/10)")
s = cmd("PHONE-1", "iPhone", "playOne", value=False)
check(s.get("afterReply") == "all", "an older phone's Play All still reaches the Mac (12/10)")
print("FAIL" if fails else "PASS")
sys.exit(1 if fails else 0)
PY
