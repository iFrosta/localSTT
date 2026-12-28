#!/bin/bash
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/localstt-live-tests.XXXXXX")
trap 'rm -rf "$work"' EXIT
xcrun swiftc Sources/LanguagePolicy.swift Sources/AudioCapture.swift Sources/LiveCapture.swift Tests/Audio/LiveTests.swift -o "$work/live-tests"
"$work/live-tests" "$@"
