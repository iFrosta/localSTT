# Build the macos-v1.1.0 disk image

Run these commands from the repository root on Apple Silicon.

```sh
macos/package-release.sh
(cd dist && shasum -a 256 -c LocalSTT-v1.1.0-macos-arm64.dmg.sha256)
```

Install the Xcode Command Line Tools, Python 3 and CMake 3.24 or newer. The first build fetches the pinned whisper.cpp checkout and both model files. Subsequent builds can reuse the local engine checkout and verified model cache. The application and static Metal helper target macOS 14.0. The packager mounts the finished image read-only, verifies the signature and both model hashes, checks the Applications link and runs the bundled CLI. It writes the image and checksum under `dist/`. Set `LOCALSTT_RELEASE_DIR` to choose another output directory.

With one valid Developer ID Application identity in the keychain, the script signs the helper and application with hardened runtime and secure timestamps, then signs the DMG. For multiple identities, set `LOCALSTT_SIGN_IDENTITY` to the desired certificate's SHA-1 fingerprint from `security find-identity -v -p codesigning`. With no identity the build uses ad-hoc signing. Set the identity to `-` to request ad-hoc explicitly. For a notarized build, set `LOCALSTT_NOTARY_PROFILE` to an existing notarytool keychain profile. This submits the signed DMG to Apple and staples and verifies the returned ticket before calculating the checksum.

Model licenses are copied from [OpenAI Whisper v20240930](https://github.com/openai/whisper/blob/v20240930/LICENSE) and [Silero VAD v5.1.2](https://github.com/snakers4/silero-vad/blob/v5.1.2/LICENSE). The model manifest identifies the exact GGML conversions. CLI notices come from the pinned whisper.cpp source tree. Resource files come from the checkout. The release tag for 918Ross/localSTT-macOS is `macos-v1.1.0`. The app includes a SHA-256 manifest of its Swift inputs, Info.plist and engine patch. Image UUIDs, file timestamps, signatures and notarization tickets can change the final DMG hash between builds.
