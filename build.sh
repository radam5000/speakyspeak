#!/bin/bash
# Build SpeakySpeak.app and install it to ~/Applications.
# --no-install builds ./SpeakySpeak.app only: verify.sh uses it so a test run
# never swaps the bundle under the deck the user is running.
set -euo pipefail
cd "$(dirname "$0")"
INSTALL=1; [ "${1:-}" = "--no-install" ] && INSTALL=0

APP=SpeakySpeak.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

V=$(cat VERSION)
B=$(cat BUILD 2>/dev/null || echo 0)   # one counter, every tested build (12/5)
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key>
	<string>SpeakySpeak</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIdentifier</key>
	<string>com.adamraabe.SpeakySpeak</string>
	<key>CFBundleName</key>
	<string>SpeakySpeak</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>$V</string>
	<key>CFBundleVersion</key>
	<string>$B</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSLocalNetworkUsageDescription</key>
	<string>SpeakySpeak lets your iPhone and iPad find this Mac on the same Wi-Fi, so they can follow what plays here.</string>
	<key>NSBonjourServices</key>
	<array><string>_speakyspeak._tcp</string></array>
</dict>
</plist>
PLIST

mkdir -p "$APP/Contents/Resources"
cp Icon/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Icon/SyGlyph.png "$APP/Contents/Resources/SyGlyph.png"
# the Updater compares this against the public repo's VERSION on main
cp VERSION "$APP/Contents/Resources/VERSION"
echo "$B" > "$APP/Contents/Resources/BUILD"
# tells the hook this app answers --encode (an older one would open instead)
echo 1 > "$APP/Contents/Resources/ENCODER"
# Settings ▸ About ▸ How it works reads this copy, so the guide in the app is
# always the guide of this version (verify.sh checks they match)
cp GUIDE.md "$APP/Contents/Resources/GUIDE.md"

# Deployment target must be set explicitly. Without -target, swiftc stamps the
# BUILD machine's OS as the minimum, so a Mac on macOS 26 produced a binary that
# refused to launch below 26 while Info.plist advertised 14.0. Everything newer
# than 14 is already behind #available checks (Liquid Glass falls back to the
# frosted card), so the two now agree. uname -m keeps Intel Macs building x86_64.
# Command Line Tools 27.0 cannot compile SwiftUI by themselves (the @State
# macro's plugin ships only inside Xcode), but still carry the macOS 26 SDK;
# pick-sdk.sh answers "" on a healthy toolchain and a -sdk path when the
# default fails its probe. Why + the failure it fixes: scripts/pick-sdk.sh.
SDK=$(bash scripts/pick-sdk.sh) || exit 1
SDKFLAG=(); [ -n "$SDK" ] && SDKFLAG=(-sdk "$SDK")
# shared/: Swift the Mac app and the iPhone and iPad app both build (12/6:
# the Tape's model first; docs/TAPE-BUILD.md). main.swift stays the entry point.
swiftc -O ${SDKFLAG[@]+"${SDKFLAG[@]}"} -target "$(uname -m)-apple-macosx14.0" main.swift shared/*.swift -o "$APP/Contents/MacOS/SpeakySpeak"
# Signing. A Mac that holds the team's iCloud profile for this app (made by
# Xcode, 12/5: "Mac Team Provisioning Profile: com.adamraabe.SpeakySpeak")
# signs with it, so the app may use the user's iCloud (CloudSync in
# main.swift). Any other Mac, and SPEAKYSPEAK_ADHOC=1, signs ad hoc as
# before: the app then runs without iCloud and never touches CloudKit.
SIGNED=""
if [ -z "${SPEAKYSPEAK_ADHOC:-}" ]; then
  SIGNED=$(/usr/bin/python3 - <<'PY' 2>/dev/null || true
import glob, os, plistlib, subprocess, hashlib, datetime
want = "Mac Team Provisioning Profile: com.adamraabe.SpeakySpeak"
ids = subprocess.run(["security", "find-identity", "-v", "-p", "codesigning"], capture_output=True, text=True).stdout
for f in sorted(glob.glob(os.path.expanduser("~/Library/Developer/Xcode/UserData/Provisioning Profiles/*.provisionprofile")), key=os.path.getmtime, reverse=True):
    raw = subprocess.run(["security", "cms", "-D", "-i", f], capture_output=True).stdout
    try: p = plistlib.loads(raw)
    except Exception: continue
    if p.get("Name") != want or p["ExpirationDate"] < datetime.datetime.now(): continue
    for c in p["DeveloperCertificates"]:
        sha = hashlib.sha1(c).hexdigest().upper()
        if sha in ids:
            print(sha + "\t" + f); raise SystemExit
PY
)
fi
if [ -n "$SIGNED" ]; then
  SHA=${SIGNED%%$'\t'*}; PROFILE=${SIGNED#*$'\t'}
  cp "$PROFILE" "$APP/Contents/embedded.provisionprofile"
  ENT=$(mktemp -t speakyspeak-ent)
  cat > "$ENT" <<ENTS
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.application-identifier</key>
	<string>878A8G2XHU.com.adamraabe.SpeakySpeak</string>
	<key>com.apple.developer.team-identifier</key>
	<string>878A8G2XHU</string>
	<key>com.apple.developer.icloud-container-identifiers</key>
	<array><string>iCloud.com.adamraabe.SpeakySpeak</string></array>
	<key>com.apple.developer.icloud-services</key>
	<array><string>CloudKit</string></array>
	<key>com.apple.developer.aps-environment</key>
	<string>development</string>
</dict>
</plist>
ENTS
  codesign --force -s "$SHA" --entitlements "$ENT" "$APP"
  rm -f "$ENT"
  echo "Signed with the team's iCloud profile"
else
  codesign --force -s - "$APP"
fi
[ "$INSTALL" = 1 ] || { echo "Built $PWD/$APP (not installed)"; exit 0; }

mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/$APP"
cp -R "$APP" "$HOME/Applications/"
echo "Installed $HOME/Applications/$APP"
