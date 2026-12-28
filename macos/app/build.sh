#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
stage=$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)/localstt-build.XXXXXX")
trap 'rm -rf "$stage"' EXIT

# The release packager owns nested code and signs the completed bundle.
bundle="$stage/LocalSTT.app"
if [[ $# != 0 ]]; then
    if [[ $# != 2 || $1 != --assemble || $2 != /*.app || -e $2 ]]; then
        echo "Usage: $0 [--assemble /absolute/new/LocalSTT.app]" >&2
        exit 2
    fi
    bundle=$2
fi
resources="$bundle/Contents/Resources"
mkdir -p "$bundle/Contents/MacOS" "$resources"
xcrun --sdk macosx swiftc -swift-version 5 -target arm64-apple-macosx14.0 -O Sources/*.swift -o "$bundle/Contents/MacOS/LocalSTT"
cp Resources/LocalSTTMenuTemplate.svg ../../native/assets/localstt.ico ../../cleanup-prompt.txt ../../dictionary.json ../../dictionary-blocklist.txt "$resources/"
python3 ../release/icon.py ../../native/assets/localstt.ico "$resources/LocalSTT.icns"
cp Info.plist "$bundle/Contents/"
xattr -cr "$bundle"
if [[ $# != 0 ]]; then exit 0; fi

mkdir -p build
codesign --force --sign "${LOCALSTT_SIGN_IDENTITY:--}" "$bundle"
codesign --verify --strict "$bundle"
ditto --norsrc --noextattr --noacl "$bundle" build/LocalSTT.app
diff -qr "$bundle/Contents" build/LocalSTT.app/Contents
