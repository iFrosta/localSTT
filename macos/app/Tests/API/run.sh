#!/bin/bash
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/localstt-api-tests.XXXXXX")
trap 'rm -rf "$work"' EXIT
xcrun swiftc Sources/LanguagePolicy.swift -swift-version 5 Sources/{LocalAPI,Session,RuntimePaths,Whisper,Vocabulary}.swift Tests/API/main.swift -o "$work/api-tests"
"$work/api-tests" "$work" "$@"
