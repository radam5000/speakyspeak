#!/bin/bash
# The Tape's model (shared/Tape.swift) and its reader's page (shared/TapeDoc.swift) against its rules (tests/tape/main.swift).
# Plain swiftc and asserts, so it runs wherever build.sh does. Exit 0 = pass.
set -u
cd "$(dirname "$0")/.."
OUT=$(mktemp -d /tmp/speakyspeak-tape-tests.XXXXXX)
trap 'rm -rf "$OUT"' EXIT
SDK=$(bash scripts/pick-sdk.sh) || exit 1
SDKFLAG=(); [ -n "$SDK" ] && SDKFLAG=(-sdk "$SDK")
swiftc ${SDKFLAG[@]+"${SDKFLAG[@]}"} -target "$(uname -m)-apple-macosx14.0" \
  shared/Tape.swift shared/TapeDoc.swift tests/tape/main.swift -o "$OUT/tape-tests" || { echo "tape tests: compile failed"; exit 1; }
"$OUT/tape-tests"
