#!/bin/bash
set -eu
dir=$(cd "$(dirname "$0")" && pwd)
app="$dir/app/build/LocalSTT.app"
cli="$dir/engine/.work/build/bin/whisper-cli"
model="$dir/engine/.work/models/ggml-large-v3-turbo-q5_0.bin"
bundled=false
if [[ -x "$app/Contents/Helpers/whisper-cli" &&
      -r "$app/Contents/Resources/Models/$(basename "$model")" &&
      -r "$app/Contents/Resources/Models/ggml-silero-v5.1.2.bin" ]]; then
    bundled=true
fi
if [[ ! -d "$app" || ( "$bundled" == false && ( ! -x "$cli" || ! -r "$model" ) ) ]]; then
    echo "Build the engine and app and prepare the multilingual model as described in macos/README.md." >&2
    exit 1
fi
# Run from local Application Support; File Provider and Documents privacy gates can
# block the child process even when the repo build passes in a developer terminal.
domain=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist")
dest="$HOME/Library/Application Support/LocalSTT Prototype"
runtime="$dest/Runtime"

install_runtime() {
    local key=$1 source=$2 target="$runtime/$(basename "$2")" previous
    previous=$(defaults read "$domain" "$key" 2>/dev/null || true)
    # A user-selected model or CLI takes precedence after migration.
    if [[ -n "$previous" && "$previous" != "$source" && "$previous" != "$target" ]]; then return 0; fi
    if ! cmp -s "$source" "$target"; then
        cp -c "$source" "$stage/$key" 2>/dev/null || cp "$source" "$stage/$key"
        mv -f "$stage/$key" "$target"
    fi
    if [[ "$previous" != "$target" ]]; then defaults write "$domain" "$key" -string "$target"; fi
}
if [[ "$bundled" == false ]]; then
    mkdir -p "$runtime"
    stage=$(mktemp -d "$runtime/.stage.XXXXXX")
    trap 'rm -rf "$stage"' EXIT
    install_runtime cli "$cli"
    install_runtime model "$model"
    vad="$dir/engine/.work/models/ggml-silero-v5.1.2.bin"
    if [[ -f "$vad" ]]; then install_runtime native_vad_path "$vad"; fi
fi
mkdir -p "$dest"
installed="$dest/LocalSTT.app"
if ! diff -qr "$app" "$installed" >/dev/null 2>&1 || ! codesign --verify --strict "$installed" 2>/dev/null; then
    if pgrep -fx "$installed/Contents/MacOS/LocalSTT" >/dev/null; then
        echo "Quit the running LocalSTT before installing this build." >&2
        exit 1
    fi
    /usr/bin/ditto --noextattr --norsrc "$app" "$installed"
fi
codesign --verify --strict "$installed"
open "$installed"
