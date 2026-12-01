#!/bin/bash
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 5 -parse-as-library Sources/{AudioCapture,CommandAutoStop,DictationModes,Session,Vocabulary,RuntimePaths,Whisper}.swift Tests/Modes/main.swift -o "$work/modes"
"$work/modes" "$work" "$@"
