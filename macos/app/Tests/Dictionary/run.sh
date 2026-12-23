#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library Sources/DictionaryPane.swift Tests/Dictionary/main.swift -o "$work/dictionary-tests"
"$work/dictionary-tests" "$work"
