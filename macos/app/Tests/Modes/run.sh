#!/bin/bash
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 5 -parse-as-library \
    Sources/{AudioCapture,CommandAutoStop,DictationModes,HotKey,MicrophoneKey,ModeShortcuts,Session,Vocabulary,RuntimePaths,LanguagePolicy,Whisper}.swift \
    Tests/Modes/{main,ShortcutTests}.swift -o "$work/modes"
"$work/modes" "$work" "$@"
