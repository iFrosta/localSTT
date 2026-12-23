#!/bin/bash
# Builds dist/LocalSTT-v1.1.0-macos-arm64.dmg and its SHA-256 sidecar.
set -euo pipefail
export LC_ALL=C
umask 022
root=$(cd "$(dirname "$0")/.." && pwd -P)
release="$root/macos/release"
work="$root/macos/engine/.work"
tag=macos-v1.1.0
version=${tag#macos-v}
name="LocalSTT-v$version-macos-arm64.dmg"
out=${LOCALSTT_RELEASE_DIR:-"$root/dist"}
fail() { echo "$*" >&2; exit 1; }

[[ $(uname -sm) == 'Darwin arm64' ]] || fail "Use a native Apple Silicon macOS shell."
[[ $(plutil -extract CFBundleShortVersionString raw "$root/macos/app/Info.plist") == "$version" ]] || fail "App version must match $tag."
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
lock="$out/.$name.lock"
mkdir "$lock" || fail "Release build already running ($lock)."
stage=""
mounted=""
cleanup() {
    if [[ -n "$mounted" ]]; then hdiutil detach "$mounted" || return; fi
    if [[ -n "$stage" ]]; then rm -rf "$stage"; fi
    rm -rf "$lock"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
stage=$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)/localstt-release.XXXXXX")
image="$stage/image"
app="$image/LocalSTT.app"
resources="$app/Contents/Resources"
helper="$app/Contents/Helpers/whisper-cli"

identities=$(security find-identity -v -p codesigning | awk '/"Developer ID Application:/ {print $2}')
identity=${LOCALSTT_SIGN_IDENTITY:-}
if [[ -z "$identity" ]]; then
    case $(echo "$identities" | awk 'NF {n++} END {print n+0}') in
        0) identity=- ;;
        1) identity=$identities ;;
        *) fail "Set LOCALSTT_SIGN_IDENTITY to a Developer ID Application certificate fingerprint." ;;
    esac
elif [[ "$identity" != - ]]; then
    echo "$identities" | grep -Fxiq -- "$identity" || fail "Use a valid Developer ID Application certificate fingerprint."
fi
profile=${LOCALSTT_NOTARY_PROFILE:-}
if [[ -n "$profile" && "$identity" == - ]]; then fail "Notarization requires Developer ID signing."; fi

# Use the same pinned checkout, patch, SDK target and static Metal backend as the dev engine.
if [[ -z ${CMAKE:-} ]] && ! command -v cmake >/dev/null && [[ -x "$work/tools/venv/bin/cmake" ]]; then
    export CMAKE="$work/tools/venv/bin/cmake"
fi
"$root/macos/engine/build.sh"
"$root/macos/verification/prepare-model.sh"
mkdir "$image"
(cd "$root" && shasum -a 256 macos/app/Sources/*.swift macos/app/Info.plist     macos/engine/reuse-language-encoding.patch) > "$stage/BuildInputs.sha256"
"$root/macos/app/build.sh" --assemble "$app"
(cd "$root" && shasum -a 256 -c "$stage/BuildInputs.sha256")
cp "$stage/BuildInputs.sha256" "$resources/"
mkdir -p "$app/Contents/Helpers" "$resources/Models" "$resources/Licenses"
install -m 755 "$work/build/bin/whisper-cli" "$helper"
for model in ggml-large-v3-turbo-q5_0.bin ggml-silero-v5.1.2.bin; do
    install -m 644 "$work/models/$model" "$resources/Models/$model"
done
cp "$release/models.sha256" "$resources/Models/"
(cd "$resources/Models" && shasum -a 256 -c models.sha256)
cp "$root/LICENSE" "$resources/Licenses/LocalSTT.txt"
cp "$release"/licenses/*.txt "$resources/Licenses/"
upstream="$work/whisper.cpp"
cp "$upstream/LICENSE" "$resources/Licenses/whisper.cpp-ggml.txt"
sed -n '/^This software is available as a choice/,$p' "$upstream/examples/miniaudio.h" > "$resources/Licenses/miniaudio.txt"
sed -n '/^ALTERNATIVE A - MIT License/,$p' "$upstream/examples/stb_vorbis.c" > "$resources/Licenses/stb_vorbis.txt"
sed -n '1,/^$/p' "$upstream/ggml/src/ggml-cpu/llamafile/sgemm.cpp" > "$resources/Licenses/llamafile.txt"
sed 's/Copyright (c) 2023-2024 The ggml authors/Copyright (c) 2023 Jeffrey Quesnelle and Bowen Peng/' "$upstream/LICENSE" > "$resources/Licenses/YaRN.txt"
for notice in "$resources"/Licenses/*.txt; do [[ -s "$notice" ]] || fail "Empty license: $notice"; done

verify_binary() {
    python3 - "$1" <<'PY'
import sys
from pathlib import Path
binary = Path(sys.argv[1])
contents = binary.read_bytes()
for prefix in (str(Path.home()) + "/", "/Users/", "/var/folders/"):
    if any(prefix.encode(fmt) in contents for fmt in ("utf-8", "utf-16-le")):
        sys.exit(f"Local build path in {binary.name}. Check compiler prefix mapping.")
PY
    [[ $(xcrun lipo -archs "$1") == arm64 ]] || fail "Expected thin arm64 binary: $1"
    [[ $(otool -l "$1" | awk '$1 == "minos" {print $2}') == 14.0 ]] || fail "Expected macOS 14.0 deployment target: $1"
    otool -L "$1" | awk 'NR > 1 && $1 !~ /^\/(System\/Library|usr\/lib)\// {print; exit 1}' || fail "Non-system dependency in $1"
}
verify_binary "$helper"
verify_binary "$app/Contents/MacOS/LocalSTT"
[[ $(plutil -extract LSMinimumSystemVersion raw "$app/Contents/Info.plist") == 14.0 ]] || fail "Unexpected minimum OS."
ln -s /Applications "$image/Applications"
xattr -cr "$app"
sign=(--force --sign "$identity")
if [[ "$identity" != - ]]; then sign+=(--timestamp); fi
codesign "${sign[@]}" --options runtime "$helper"
codesign "${sign[@]}" --options runtime --entitlements "$release/audio-input.plist" "$app"
codesign --verify --deep --strict "$app"

hdiutil create -fs APFS -volname "LocalSTT $version" -srcfolder "$image" -format UDZO "$stage/$name"
if [[ "$identity" != - ]]; then codesign "${sign[@]}" "$stage/$name"; fi
if [[ -n "$profile" ]]; then
    xcrun notarytool submit "$stage/$name" --keychain-profile "$profile" --wait
    xcrun stapler staple "$stage/$name"
    xcrun stapler validate "$stage/$name"
fi
hdiutil verify "$stage/$name"
mkdir "$stage/mount"
hdiutil attach -readonly -nobrowse -mountpoint "$stage/mount" "$stage/$name"
mounted="$stage/mount"
installed="$mounted/LocalSTT.app"
[[ $(readlink "$mounted/Applications") == /Applications ]]
codesign --verify --deep --strict "$installed"
(cd "$installed/Contents/Resources/Models" && shasum -a 256 -c models.sha256)
"$installed/Contents/Helpers/whisper-cli" --help >/dev/null 2>&1
hdiutil detach "$mounted"
mounted=""
cp "$stage/$name" "$lock/$name"
(cd "$lock" && shasum -a 256 "$name" > "$name.sha256" && shasum -a 256 -c "$name.sha256")
mv -f "$lock/$name" "$lock/$name.sha256" "$out/"
echo "$out/$name"
cat "$out/$name.sha256"
