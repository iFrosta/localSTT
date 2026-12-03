# LocalSTT for macOS

## Install on macOS

LocalSTT runs on Apple Silicon Macs with macOS 14 or later. The disk image includes the menu bar app, the whisper.cpp Metal engine, multilingual Whisper large-v3-turbo Q5_0 and Silero VAD. The first launch can transcribe speech offline.

1. Download the macOS DMG and its SHA-256 checksum from the macOS release page. [Download LocalSTT for Apple Silicon](https://github.com/918Ross/localSTT/releases/tag/macos-v1.0.0) In the download directory, run `shasum -a 256 -c <checksum-filename>`, substituting the name of the checksum file.
2. Open the disk image, drag **LocalSTT** to **Applications**, eject the image and launch LocalSTT from Applications. Quit any running prototype first.
3. Open **Settings… → Диагностика** from the microphone in the menu bar. Allow **Microphone** to record and **Accessibility** to enter text into the focused editor.
4. Click an editable field. Press **Control–Option–Space**, speak, then press the shortcut again. You can also hold it while speaking and release it to finish. Choose **Ввод текста → Вставка через ⌘V** for whole-phrase insertion.

The settings window is in Russian. English, Russian and mixed speech are covered by the recognition tests. Ollama is optional for AI cleanup. The local API listens on `127.0.0.1:7777` by default.

Version 1.0.0 uses an ad-hoc signature and lacks Apple notarization. Gatekeeper can require confirmation on first launch. [Apple’s guide to opening downloaded apps](https://support.apple.com/en-us/102445)

## Установка на macOS

Скачайте DMG для Apple Silicon и файл контрольной суммы со страницы релиза. [Скачать LocalSTT для Apple Silicon](https://github.com/918Ross/localSTT/releases/tag/macos-v1.0.0) Откройте образ, перетащите **LocalSTT** в **Программы** и запустите оттуда. Для установки достаточно macOS 14 или новее. Whisper large-v3-turbo, Silero VAD и движок Metal входят в образ.

В меню микрофона выберите **Settings… → Диагностика** и разрешите приложению доступ к микрофону и универсальному доступу. Поставьте курсор в поле ввода. Нажмите **⌃⌥Space**, продиктуйте фразу и нажмите сочетание ещё раз. Для вставки фразы целиком выберите **Ввод текста → Вставка через ⌘V**. [Настройки и горячие клавиши](app/README.md)

## Сборка из исходников

Команды выполняются из корня репозитория. Сборка требует Apple Silicon, Command Line Tools для Xcode, Git и CMake 3.24+. Для проверки на синтетической речи нужны python3 и установленные системные голоса Samantha и Milena. Первый запуск скриптов сборки и подготовки весов требует интернета.

```sh
# В текущей рабочей копии CMake уже лежит в локальном окружении движка.
# В новом клоне используется cmake из PATH.
if [ -x "$PWD/macos/engine/.work/tools/venv/bin/cmake" ]; then
    export CMAKE="$PWD/macos/engine/.work/tools/venv/bin/cmake"
fi
macos/engine/build.sh
macos/verification/prepare-model.sh
macos/app/build.sh
macos/app/test.sh
macos/verification/check-speech.sh
macos/run.sh
```

Скрипт запуска подставляет пути собранного CLI и модели, если пользователь ещё не выбрал их в меню. Используется многоязычная large-v3-turbo Q5_0, загрузка весов 574 041 195 байт. Во время диктовки аудио обрабатывается локально. Прототип создаёт процесс whisper-cli для каждой фразы. Задержка включает инициализацию движка и модели. Интерфейс C с постоянным контекстом остаётся следующим этапом.

Команда проверки синтезирует контрольные WAV средствами macOS, объединяет русский и английский фрагменты для смешанного примера и распознаёт каждый файл с автоопределением языка. В начале вывода указан каталог с текстами и журналами. Скрипт проверяет наличие результата и выделение памяти модели на Metal. Точность определяется сравнением текстов с произнесёнными фразами. Файлы остаются в игнорируемом Git каталоге движка.

Сведения о разрешениях и безопасной проверке ввода приведены в [инструкции приложения](app/README.md). Параметры сборки движка и тест на записи человеческой речи — в [инструкции движка](engine/README.md).

## Проверки

`macos/app/test.sh` проверяет запись аудио, отмену, настройки, горячие клавиши, потоковую диктовку, доставку текста и HTTP API. `macos/verification/check-speech.sh` сверяет распознанные слова на английском, русском и смешанной речи и проверяет ускорение Metal. Локальную сборку проверяли на M1 Pro с 16 ГБ памяти под macOS 26.5.1.

`macos/run.sh` устанавливает сборку разработчика в `~/Library/Application Support/LocalSTT Prototype/`. Модели и CLI для этой сборки хранятся рядом с приложением. В релизе они входят в пакет `LocalSTT.app`.

## Сборка DMG

Из корня репозитория запустите `macos/package-release.sh`. Скрипт собирает приложение и движок, проверяет SHA-256 обеих моделей, подпись и содержимое смонтированного образа. Пакет и контрольная сумма появятся в `dist/`. Для подписи Developer ID можно указать отпечаток сертификата в `LOCALSTT_SIGN_IDENTITY`, для нотарификации — профиль Keychain в `LOCALSTT_NOTARY_PROFILE`.
