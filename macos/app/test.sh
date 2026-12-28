#!/bin/bash
set -eu
cd "$(dirname "$0")"
mkdir -p build
xcrun swiftc Sources/HotKey.swift Sources/MicrophoneKey.swift Sources/Session.swift Sources/Vocabulary.swift Sources/DeliveryTiming.swift Sources/RuntimePaths.swift Sources/Whisper.swift Sources/LanguagePolicy.swift Tests/main.swift -o build/session-tests
fixture=$(mktemp -d "$PWD/build/test files.XXXXXX")
trap 'rm -rf "$fixture"' EXIT
build/session-tests "$fixture" "$@"
afinfo "$fixture/sample.wav"

# A distinct executable domain keeps UI test writes away from the real preferences.
xcrun swiftc Sources/RuntimePaths.swift Sources/Settings.swift Sources/DictionaryPane.swift Sources/Evaluation.swift Sources/History.swift Sources/HotKey.swift Sources/MicrophoneKey.swift Sources/ModeShortcuts.swift \
    Sources/Session.swift Sources/DeliveryTiming.swift Sources/DictationModes.swift \
    Tests/Settings/main.swift -o "$fixture/settings-test-$(uuidgen)"
"$fixture"/settings-test-*

xcrun swiftc Sources/AudioCapture.swift Tests/Audio/main.swift -o "$fixture/audio-tests"
"$fixture/audio-tests"

xcrun swiftc Sources/Session.swift Tests/Audio/FinalizationTests.swift -o "$fixture/finalization-tests"
"$fixture/finalization-tests"

xcrun swiftc Sources/Target.swift Sources/DeliveryTiming.swift Tests/ClipboardTests.swift -o "$fixture/clipboard-tests"
"$fixture/clipboard-tests"

Tests/Audio/test-live.sh
Tests/Modes/run.sh
Tests/API/run.sh

Tests/Evaluation/run.sh
Tests/Dictionary/run.sh
