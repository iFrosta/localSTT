# LocalSTT for macOS

[Русская инструкция](#установка-на-macos) · [Project overview](../README.md) · [App settings](app/README.md)

## Install on macOS

LocalSTT requires Apple Silicon and macOS 14 or later. The disk image bundles the menu bar app, the whisper.cpp Metal engine, multilingual Whisper large-v3-turbo Q5_0, and Silero VAD. Speech recognition works offline from the first launch.

[Download LocalSTT 1.1.0 for Apple Silicon](https://github.com/918Ross/localSTT-macOS/releases/download/macos-v1.1.0/LocalSTT-v1.1.0-macos-arm64.dmg) · [Release and checksum](https://github.com/918Ross/localSTT-macOS/releases/tag/macos-v1.1.0)

**Upgrading with history enabled?** Back up `~/Library/Application Support/LocalSTT/history.jsonl` before the first launch if you need older entries. By default, version 1.1.0 removes entries older than seven days when history is enabled. Choose **History → Keep History For → Forever** to keep future entries indefinitely.

1. Download the DMG and checksum to the same folder and run `shasum -a 256 -c LocalSTT-v1.1.0-macos-arm64.dmg.sha256` there.
2. Quit any running copy via **Quit LocalSTT**. Open the disk image, drag **LocalSTT** to **Applications**, eject the image, and launch LocalSTT from Applications.
3. Open **Settings… → Diagnostics** from the microphone menu. Allow **Microphone** to record and **Accessibility** to enter text into the focused editor.
4. Click an editable field. Press **Control–Option–Space**, speak, then press the shortcut again. You can also hold it while speaking and release it to finish. In **Text Input**, choose paste with **⌘V** to insert the entire phrase at once.

English, Russian, and mixed speech are covered by the recognition tests. Ollama is optional for AI cleanup. The local API listens on `127.0.0.1:7777` by default.

If Gatekeeper blocks the first launch, verify the download and follow Apple’s instructions for **Open Anyway**. [Apple’s guide to opening downloaded apps](https://support.apple.com/en-us/102445)

## Установка на macOS

Нужен Mac с Apple Silicon и macOS 14 или новее. В образ входят Whisper large-v3-turbo, Silero VAD и движок Metal. [Скачать LocalSTT 1.1.0 для Apple Silicon](https://github.com/918Ross/localSTT-macOS/releases/download/macos-v1.1.0/LocalSTT-v1.1.0-macos-arm64.dmg) · [Релиз и контрольная сумма](https://github.com/918Ross/localSTT-macOS/releases/tag/macos-v1.1.0)

**Если вы включали историю**, перед первым запуском сохраните копию `~/Library/Application Support/LocalSTT/history.jsonl`, чтобы не потерять старые записи. При включённой истории версия 1.1.0 по умолчанию удаляет записи старше семи дней. Для дальнейшего хранения без ограничения выберите **История → Срок хранения → Бессрочно**.

Скачайте DMG и контрольную сумму в одну папку и выполните в ней команду `shasum -a 256 -c LocalSTT-v1.1.0-macos-arm64.dmg.sha256`. Завершите запущенную копию через **Quit LocalSTT**, перетащите **LocalSTT** в папку **Программы**, извлеките образ и откройте приложение.

В меню микрофона выберите **Settings… → Diagnostics** и разрешите приложению доступ к микрофону и универсальному доступу. Поставьте курсор в поле ввода. Нажмите **⌃⌥Space**, продиктуйте фразу и нажмите сочетание ещё раз. Для вставки фразы целиком выберите вставку через **⌘V** в разделе **Text Input**. [Настройки и горячие клавиши](app/README.md)

Если Gatekeeper блокирует первый запуск, проверьте контрольную сумму и следуйте [инструкции Apple по открытию приложения из доверенного источника](https://support.apple.com/ru-ru/102445).

## Build from source

On Apple Silicon, install the Xcode Command Line Tools, Git, and CMake 3.24 or newer. The first run downloads the pinned engine and model files. Run these commands from the repository root.

```sh
macos/engine/build.sh
macos/verification/prepare-model.sh
macos/app/build.sh
macos/run.sh
```

The launcher installs a developer copy in `~/Library/Application Support/LocalSTT Prototype/` and supplies the engine and model paths if you have yet to choose them. The app launches `whisper-cli` for each phrase, so recognition time includes engine and model startup. [Engine build and verification details](engine/README.md)

## Сборка из исходников

На Mac с Apple Silicon установите Command Line Tools для Xcode, Git и CMake 3.24 или новее. Первый запуск скриптов скачивает закреплённую версию движка и файлы моделей. Выполните команды из корня репозитория в порядке, указанном в [разделе Build from source](#build-from-source). Скрипт запуска устанавливает сборку разработчика в `~/Library/Application Support/LocalSTT Prototype/` и подставляет пути к движку и модели, если пользователь ещё не выбрал свои.

## Verification / Проверки

The macOS build was tested on an M1 Pro with 16 GB of memory running macOS 26.5.1. `macos/app/test.sh` covers audio capture, cancellation, settings, shortcuts, live dictation, text delivery, and the HTTP API. With Python 3 and the macOS voices Samantha and Milena installed, run `macos/verification/check-speech.sh` to check English, Russian, and mixed synthetic speech and confirm Metal acceleration. The script prints the directory containing the transcripts and logs.

Сборку проверяли на M1 Pro с 16 ГБ оперативной памяти под macOS 26.5.1. Скрипт `macos/app/test.sh` проверяет запись, отмену, настройки, сочетания клавиш, потоковую диктовку, ввод текста и HTTP API. Для проверки английской, русской и смешанной речи и ускорения Metal запустите `macos/verification/check-speech.sh`. Нужны Python 3 и системные голоса Samantha и Milena. Путь к расшифровкам и журналам выводится при запуске.

## Package the DMG / Сборка DMG

Run `macos/package-release.sh` from the repository root. The packager verifies both model hashes, the signature, and the mounted image. It writes the disk image and checksum under `dist/`. Set `LOCALSTT_SIGN_IDENTITY` to select a Developer ID signing identity and `LOCALSTT_NOTARY_PROFILE` to use a Keychain profile for notarization. [Packaging details](release/README.md)

Запустите `macos/package-release.sh` из корня репозитория. Скрипт проверяет контрольные суммы обеих моделей, подпись и содержимое смонтированного образа. Образ и контрольная сумма появятся в `dist/`. Для выбора сертификата Developer ID задайте `LOCALSTT_SIGN_IDENTITY`, для нотарификации — `LOCALSTT_NOTARY_PROFILE`. [Подробности сборки образа](release/README.md)
