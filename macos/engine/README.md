# whisper.cpp для macOS arm64

Движок собирается из [whisper.cpp v1.8.2](https://github.com/ggml-org/whisper.cpp/releases/tag/v1.8.2)
по зафиксированному Git-коммиту `4979e04f5dcaccb36057e059bbaed8a2f5288315`.
Сборка выбирает Apple Clang и macOS SDK через `xcrun`, целевую архитектуру
`arm64` и минимальную версию macOS 14.0. CLI статически связывает whisper.cpp
и GGML. В бинарник встроен исходник Metal-шейдеров, который macOS компилирует
при инициализации GPU.

## Сборка

Нужны Apple Silicon, Command Line Tools для Xcode или Xcode, Git и CMake
3.24 или новее. Из корня репозитория:

```sh
./macos/engine/build.sh
file macos/engine/.work/build/bin/whisper-cli
otool -L macos/engine/.work/build/bin/whisper-cli
```

Первая сборка загружает исходники с GitHub. Повторный запуск проверяет
ревизию и чистоту отслеживаемых файлов и использует локальную копию.
Для компиляции скрипт распаковывает эту ревизию в отдельный каталог и применяет
`reuse-language-encoding.patch`. При автоматическом определении языка первое
окно звука уже обработано энкодером. Для расшифровки с начала записи движок
повторно использует этот результат при совпадении размера аудиоконтекста.
Следующие окна кодируются обычным способом. Проверка
`macos/verification/check-speech.sh` сверяет текст и число проходов энкодера.
`CMAKE` позволяет указать абсолютный путь к CMake, `JOBS` задаёт число
параллельных задач. Версии Apple Clang и SDK зависят от выбранного окружения.
Фиксация ревизии и параметров сборки даёт воспроизводимую конфигурацию.
Сборка проверена на macOS 26.5.1 с CMake 3.31.6, Apple Clang 21.0.0 и SDK 26.5.

## Локальный WAV

Передайте путь к модели whisper.cpp в формате GGML и к локальной записи.
Для предсказуемого ввода используйте WAV PCM 16-bit, 16 кГц, mono.
Ключ `-l` задаёт язык. Для русского нужен многоязычный файл модели и `-l ru`.

```sh
./macos/engine/.work/build/bin/whisper-cli \
  -m /path/to/ggml-model.bin -f /path/to/audio.wav -l en
```

Metal включён по умолчанию. Для прогона на CPU добавьте `--no-gpu`.
Распознавание с локальной моделью выполняется офлайн.

## Проверка на образце

```sh
./macos/engine/smoke-test.sh
```

При первом запуске тест загружает [tiny.en](https://huggingface.co/ggerganov/whisper.cpp/blob/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-tiny.en.bin)
и проверяет SHA-256. Тест использует 11-секундный `samples/jfk.wav` из
закреплённой ревизии и завершается успешно, когда CLI распознаёт контрольную
фразу и журнал подтверждает выбор Metal и размещение весов в его буфере.

После загрузки модели проверку можно повторить с запретом сетевого доступа:

```sh
sandbox-exec -p '(version 1) (allow default) (deny network*)' ./macos/engine/smoke-test.sh
```

Все локальные артефакты лежат в `macos/engine/.work/`:

- `build/bin/whisper-cli` — исполняемый файл.
- `build/src/libwhisper.a` и `build/ggml/src/` — статические библиотеки.
- `whisper.cpp/include/whisper.h` — публичный заголовок C API.
- `models/ggml-tiny.en.bin` и `whisper.cpp/samples/jfk.wav` — данные теста.
- `smoke/run.*/` — отдельный каталог каждого прогона с текстом и журналом Metal.
