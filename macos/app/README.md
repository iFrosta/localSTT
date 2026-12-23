# LocalSTT menu bar app

[Install from the DMG](../README.md#install-on-macos) · [Build from source](../README.md#build-from-source) · [Настройки на русском](#настройки)

## Settings

Click the microphone icon in the menu bar and choose **Settings…**. The **Save** and **Discard Changes** buttons appear when an edit is pending. **Save** applies edits across sections. The start-at-login switch and actions that open or edit files take effect immediately.

- **General → Interface Language** switches the app between **English** and **Русский**. Speech recognition has its own language setting. [Show the language selector](../../docs/images/macos/interface-language.png)
- **Audio** selects the microphone and controls input normalization.
- **Hotkeys** lets you rebind dictation, cleanup, voice commands, and cancellation.
- **Text Input** controls how the app inserts the final transcript. Choose typing as keystrokes, paste with **⌘V**, or **Accessibility (AX)**. Typing groups characters into short bursts at fast speeds. The default interval is 0.001 seconds per character. Set the interval to 0 for no added pause. Paste has its own clipboard restore delay. If you choose to restore the previous clipboard, LocalSTT restores it only if another app has left it alone.
- **Text Input** also has an option to insert confirmed sentences while you speak. Live dictation needs access to the original text field through Accessibility and requires you to release the shortcut modifiers. If the editor rejects input or focus moves, the final transcript is available on the clipboard.
- **AI Cleanup** configures the optional local Ollama pass. **Voice Commands** uses the configured actions in `commands.json`.
- **Advanced** selects Metal or CPU and lets you point LocalSTT at a different recognizer or model. The Whisper model file determines its quantization.
- **History** enables full transcript history, which is off by default. LocalSTT saves the latest completed transcript to `~/Library/Application Support/LocalSTT/last-transcript.txt`. If you enable history, `history.jsonl` is saved in the same folder.

### Changes in 1.1.0

- **History** offers Copy on each recent entry and in its context menu. With history enabled, entries expire after 7 days by default. Choose 1, 3, 7, 14 or 30 days, or Forever. The last transcript is separate.
- **Dictionary** lists terms and replacement rules. Removing a term blocks it from automatic re-addition. Optionally enable daily updates from up to seven days of local history while the app runs.
- **Evaluation** can retain audio and transcripts for model comparisons. Recording is off by default. If enabled, the most recent 50 unchecked examples are retained by default. Play, correct and confirm an example to keep it until you delete it. Data stays in the local support folder under `eval/`. Clearing text history does not remove evaluation recordings.
- **General → Live Model** selects optional GGML weights for live sentences. The main model handles the final pass. If the results disagree, the full transcript is copied without rewriting text already entered. **Advanced → Whisper Language Codes** restricts automatic detection in the patched engine. Use `auto` alone to allow all languages.

## Shortcuts and permissions

| Default shortcut | Action |
| --- | --- |
| **Control–Option–Space** | Dictate |
| **Control–Option–Return** | Dictate with Ollama cleanup |
| **Control–Option–C** | Run a configured voice command |
| **Escape** | Cancel the active session |

Tap once to start and again to finish. Hold for at least 0.45 seconds and release to finish. You can also use **Start recording** and **Stop and transcribe** in the microphone menu.

Open **Settings… → Diagnostics** to check **Microphone** for recording and **Accessibility** for automatic text entry. macOS requires **Input Monitoring** for the optional F5 microphone key, modifier-only shortcuts, and overlapping shortcuts. If F5 also starts Apple Dictation, change its shortcut in **System Settings → Keyboard**, or choose a different LocalSTT shortcut in **Hotkeys**.

If LocalSTT only copies text to the clipboard and **Diagnostics** shows that Accessibility is unavailable, remove the old LocalSTT entry from **System Settings → Privacy & Security → Accessibility**. Add the copy you actually run, enable it, and restart LocalSTT. Use `/Applications/LocalSTT.app` for the DMG install or `~/Library/Application Support/LocalSTT Prototype/LocalSTT.app` for a developer build.

## Настройки

Выберите **Settings…** в меню микрофона. Чтобы применить изменения, нажмите **Save**. Переключатель автозапуска и действия с файлами срабатывают сразу.

- В **General → Interface Language** выберите **English** или **Русский**. Язык распознавания речи задаётся отдельно.
- В **Audio** выберите микрофон и настройте нормализацию громкости. В **Hotkeys** можно переназначить все четыре сочетания из таблицы выше.
- В **Text Input** выберите ввод с клавиатуры, вставку через **⌘V** или **Accessibility (AX)**. При малом интервале приложение вводит текст короткими группами. По умолчанию задано 0,001 с на символ. Ноль убирает паузу. Для вставки через **⌘V** задержка восстановления буфера задаётся отдельно. LocalSTT восстанавливает прежнее содержимое, если за это время его никто не заменил.
- В **Text Input** также можно включить ввод подтверждённых предложений во время записи. Для этого LocalSTT нужен доступ к исходному полю через Accessibility, а клавиши-модификаторы нужно отпустить. Если поле отклонит ввод или фокус сменится, итоговая расшифровка будет доступна в буфере обмена.
- В **AI Cleanup** можно настроить обработку текста через локальный Ollama. **Voice Commands** использует действия из `commands.json`. В **Advanced** можно выбрать Metal или CPU и указать пути к движку и модели.
- В **History** можно включить полную историю. По умолчанию она выключена. Последняя завершённая диктовка сохраняется в `~/Library/Application Support/LocalSTT/last-transcript.txt`. При включённой истории в той же папке создаётся `history.jsonl`.

### Изменения в 1.1.0

- В **Истории** можно скопировать запись кнопкой или через контекстное меню. При включённой истории срок хранения по умолчанию составляет 7 дней. Доступны 1, 3, 7, 14, 30 дней и бессрочное хранение. Последняя диктовка хранится отдельно.
- В **Словаре** можно удалить термин или замену. Удалённый термин блокируется для автодобавления. По желанию приложение раз в сутки обновляет словарь по локальной истории за последние семь дней.
- В **Оценке качества** можно включить сохранение аудио и текста для сравнения моделей. По умолчанию запись выключена. При включении сохраняются последние 50 непроверенных примеров. Запись можно прослушать, исправить текст и подтвердить. Подтверждённые записи остаются в папке `eval/` до ручного удаления. Очистка истории текста их не затрагивает.
- В **Общих** можно выбрать отдельную модель GGML для ввода во время речи. Итоговый текст распознаёт основная модель. При расхождении полный результат копируется в буфер, ранее введённый текст сохраняется. В разделе **Дополнительно → Коды языков Whisper** задайте языки для автоопределения. Значение `auto` без других кодов разрешает все языки.

## Клавиши и разрешения

**Control–Option–Space** запускает диктовку, **Control–Option–Return** — диктовку с обработкой через Ollama, **Control–Option–C** — распознавание настроенной голосовой команды, а **Escape** отменяет текущую сессию. Нажмите сочетание один раз, чтобы начать запись, и ещё раз, чтобы закончить. Если удерживать сочетание не менее 0,45 с, запись завершится при отпускании. Проверить запись можно и через пункты **Start recording** и **Stop and transcribe** в меню микрофона.

В **Settings… → Diagnostics** проверьте разрешения **Microphone** для записи и **Accessibility** для автоматического ввода. **Input Monitoring** нужен для клавиши F5 с микрофоном, сочетаний из одних модификаторов и сочетаний с общим префиксом. Если F5 запускает и системную диктовку, измените её сочетание в **Системных настройках → Клавиатура** или выберите другое сочетание в **Hotkeys**.

Если текст попадает только в буфер, а в **Diagnostics** нет доступа **Accessibility**, удалите старую запись LocalSTT из списка **Системные настройки → Конфиденциальность и безопасность → Универсальный доступ**. Добавьте запускаемую копию, включите переключатель и перезапустите приложение. Для установки из DMG путь к приложению — `/Applications/LocalSTT.app`, для сборки разработчика — `~/Library/Application Support/LocalSTT Prototype/LocalSTT.app`.

## Local API / Локальный API

The **API** section sets the address and port, which take effect after restart. The default is `127.0.0.1:7777`. In addition to the endpoints below, `GET /metrics` reports performance data.

В разделе **API** задаются адрес и порт. Изменения вступают в силу после перезапуска. Адрес по умолчанию — `127.0.0.1:7777`. Показатели производительности доступны через `GET /metrics`.

```sh
curl -fsS http://127.0.0.1:7777/health
curl -fsS http://127.0.0.1:7777/v1/audio/transcriptions -F file=@speech.wav -F response_format=text
```

## Evaluation / Оценка качества

Run from the checkout with Python 3.10+ after confirming at least one recording. The first command measures a full pass per file including model loading, without dictionary corrections or VAD. The second uses Xcode Command Line Tools to replay 16 kHz mono PCM16 WAV files through the live sentence detector. Final insertion delay uses the measured full pass. No text is sent to other apps.

После подтверждения хотя бы одной записи запустите из корня проекта с Python 3.10+. Время включает загрузку модели для каждого файла. Первая команда выполняет полный проход без словарных замен и VAD. Вторая использует Xcode Command Line Tools для воспроизведения WAV (16 кГц, моно, PCM16) в режиме потоковой диктовки. Финальная задержка оценивается по времени полного прохода. В другие приложения текст не вводится.

```sh
folder="$HOME/Library/Application Support/LocalSTT/eval"
python3 eval_benchmark.py --dir "$folder" --adapter whisper-cli --beam-size 5
python3 eval_benchmark.py --dir "$folder" --adapter whisper-cli --beam-size 5 --live --include-live
```

## Developer checks / Проверка сборки

Run from the repository root. To exercise the real recognizer, pass paths to the CLI, model, and a sample WAV. For a manual test, use a TextEdit document or a Telegram draft. Check tap, hold, and cancel, then move focus before ending a recording to test what happens to the transcript.

Запустите из корня репозитория. Чтобы проверить реальное распознавание, передайте пути к CLI, модели и контрольному WAV. Для ручной проверки подойдёт документ TextEdit или черновик в Telegram. Проверьте короткое нажатие, удержание и отмену, затем смените поле перед окончанием записи и проверьте, где окажется расшифровка.

```sh
macos/app/test.sh
macos/app/test.sh /absolute/path/whisper-cli /absolute/path/ggml-model.bin /absolute/path/speech.wav
```

To reuse a signing identity across developer builds, set `LOCALSTT_SIGN_IDENTITY` when running `macos/app/build.sh`. List available identities with `security find-identity -v -p codesigning`. With ad-hoc signing, macOS may ask for permissions again after a rebuild.
