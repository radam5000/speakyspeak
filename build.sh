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
swiftc -O ${SDKFLAG[@]+"${SDKFLAG[@]}"} -target "$(uname -m)-apple-macosx14.0" main.swift -o "$APP/Contents/MacOS/SpeakySpeak"
codesign --force -s - "$APP"
[ "$INSTALL" = 1 ] || { echo "Built $PWD/$APP (not installed)"; exit 0; }

mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/$APP"
cp -R "$APP" "$HOME/Applications/"
echo "Installed $HOME/Applications/$APP"
