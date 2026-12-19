# Put the SpeakySpeak app in ~/Applications (sourced by install.sh). Version 3 on (12/12).
#
# The app needs its iCloud entitlement, which only a build signed by Adam's team carries,
# so a user's clone no longer builds it: it downloads the notarized zip for this clone's
# VERSION from the mirror's GitHub release, checks it is notarized and signed by team
# 878A8G2XHU, and puts it in place. The working repo (Adam's) builds from source instead.
#
# An app already running is left to the caller: the old app's updater relaunches
# ~/Applications/SpeakySpeak.app itself once this finishes (main.swift, relaunch()), and a
# fresh install opens it below. Replacing the bundle under a running app is safe on macOS.
#
# Knobs for tests: SPEAKYSPEAK_APP_ZIP=<path or URL> instead of the release download;
# SPEAKYSPEAK_APPS=<folder> instead of ~/Applications; SPEAKYSPEAK_NO_OPEN=1.

get_app() {
  local apps="${SPEAKYSPEAK_APPS:-$HOME/Applications}"
  local dest="$apps/SpeakySpeak.app"
  mkdir -p "$apps"
  if git remote get-url origin 2>/dev/null | grep -q -- "-private"; then
    # Adam's working repo: the build from source (it raises the build number itself)
    rebuild/Mac/build.sh
    return
  fi
  # tests only: an app to copy as it is, unchecked (tests/run-setup-tests.sh)
  if [ -n "${SPEAKYSPEAK_TEST_APP:-}" ]; then
    rm -rf "$dest"; ditto "$SPEAKYSPEAK_TEST_APP" "$dest"; echo "Installed SpeakySpeak (test copy) to $dest"; return
  fi
  local ver; ver=$(cat VERSION)
  local src="${SPEAKYSPEAK_APP_ZIP:-https://github.com/radam5000/speakyspeak/releases/download/v$ver/SpeakySpeak-$ver.zip}"
  local tmp; tmp=$(mktemp -d /tmp/speakyspeak-app.XXXXXX)
  echo "Getting SpeakySpeak $ver..."
  if [[ "$src" == http* ]]; then
    curl -fsSL --retry 3 -o "$tmp/app.zip" "$src" || { echo "ERROR: could not download $src"; rm -rf "$tmp"; return 1; }
  else
    cp "$src" "$tmp/app.zip"
  fi
  ditto -x -k "$tmp/app.zip" "$tmp" || { echo "ERROR: the download is not a zip"; rm -rf "$tmp"; return 1; }
  local app="$tmp/SpeakySpeak.app"
  [ -d "$app" ] || { echo "ERROR: no SpeakySpeak.app in the download"; rm -rf "$tmp"; return 1; }
  # signed by Adam's team and notarized, or nothing is installed. codesign's answer is read
  # whole first: piped into grep -q under install.sh's pipefail, grep left at the match, codesign
  # died of the closed pipe, and a good app was refused most of the time (7 of 10 in one test, 19 Dec).
  local signer; signer=$(codesign -dvv "$app" 2>&1) || signer=""
  if ! codesign --verify --deep --strict "$app" 2>/dev/null \
     || [[ $'\n'"$signer"$'\n' != *$'\nTeamIdentifier=878A8G2XHU\n'* ]] \
     || ! spctl -a -t exec "$app" 2>/dev/null; then
    echo "ERROR: the downloaded app is not signed and notarized by SpeakySpeak's developer; nothing was installed"
    rm -rf "$tmp"; return 1
  fi
  # the app it replaces goes to the Trash (the old app, or an older new one)
  if [ -d "$dest" ]; then
    if command -v trash >/dev/null 2>&1; then trash "$dest"
    else mv "$dest" "$HOME/.Trash/SpeakySpeak $(date +%Y-%m-%d-%H%M%S).app"; fi
  fi
  ditto "$app" "$dest"
  rm -rf "$tmp"
  echo "Installed SpeakySpeak $ver to $dest"
}

# A fresh install (nothing running): open it in the menu bar, quietly.
open_app_if_idle() {
  [ "${SPEAKYSPEAK_NO_OPEN:-}" = 1 ] && return 0
  pgrep -x SpeakySpeak >/dev/null 2>&1 && return 0
  open -g "${SPEAKYSPEAK_APPS:-$HOME/Applications}/SpeakySpeak.app" 2>/dev/null || true
}
