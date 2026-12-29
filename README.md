# LocalSTT

**Hold a hotkey, talk, let go — the text is typed where your cursor already is.**
Speech recognition that runs entirely on your own GPU, with a Windows 11 tray app,
an optional AI cleanup pass and an OpenAI-compatible HTTP endpoint.

Nothing is uploaded. No account, no API key, no network calls except the ones you ask
for — the model is downloaded once and everything after that is local. The application
is native C++: no Python, no virtual environment, no CUDA Toolkit at runtime.

[Русская версия](README.ru.md)

**macOS on Apple Silicon:** [Install the macOS menu bar app](macos/README.md#install-on-macos).

![The Hotkeys page of the settings window](docs/images/settings-hotkeys.png)

---

## Contents

- [What it does](#what-it-does)
- [System requirements](#system-requirements)
- [Install](#install)
- [Hotkeys](#hotkeys)
- [Settings](#settings)
- [Delivery and the clipboard](#delivery-and-the-clipboard)
- [Recording a conversation](#recording-a-conversation)
- [Dictionary](#dictionary)
- [Evaluation: your own test set](#evaluation-your-own-test-set)
- [AI cleanup](#ai-cleanup)
- [Voice commands](#voice-commands)
- [HTTP API](#http-api)
- [Self-test and health](#self-test-and-health)
- [Updates](#updates)
- [Autostart](#autostart)
- [Files and folders](#files-and-folders)
- [How it is built](#how-it-is-built)
- [Dependencies](#dependencies)
- [The Python version](#the-python-version)
- [Does it run on macOS or Linux?](#does-it-run-on-macos-or-linux)
- [Privacy](#privacy)
- [License](#license)

---

## What it does

| | |
| --- | --- |
| **Dictate anywhere** | Hold `Ctrl+Win`, talk, let go. The text goes into whatever field had focus — a browser, an IDE, a chat box, a terminal. Tap instead of hold to start, tap again to stop. |
| **Runs on your GPU** | Whisper on [CTranslate2](https://github.com/OpenNMT/CTranslate2), called directly from C++, `large-v3-turbo` by default. Several times faster than real time on a modern card. |
| **AI cleanup** | `Ctrl+Shift+Win` sends the transcript through a local [Ollama](https://ollama.com) model first, which strips filler words and fixes punctuation without changing what you said. |
| **Records conversations** | `Ctrl+Alt+Shift+R` records what the computer plays together with your microphone, a call for instance. Stop it and the whole recording is transcribed, pasted and saved. |
| **Voice commands** | `Ctrl+Alt+Win` matches what you said against `commands.json` and runs it. Nothing is typed. Only listed actions can run. |
| **Types or pastes** | Types character by character by default, which works in fields that block paste; switch to clipboard paste when you want speed. |
| **Rebindable** | Every hotkey is yours to change, from the settings window. Any key, not just modifiers. |
| **HTTP API** | An OpenAI-compatible `/v1/audio/transcriptions` endpoint on `127.0.0.1`, so other tools can use the same running model. |
| **Says what is wrong** | A self-test checks the driver, VRAM, CUDA DLLs, microphone and port, and says what to do about each failure instead of crashing later. |

---

## System requirements

| | Required | Notes |
| --- | --- | --- |
| **OS** | Windows 10 version 2004 (build 19041) or newer, 64-bit | Windows 11 is what it is developed against; the tray menu and settings window draw the Windows 11 look. |
| **GPU** | NVIDIA, compute capability 7.0 or newer (RTX 20-series, GTX 16-series, Volta and up) | **There is no CPU fallback.** LocalSTT refuses to start without a usable CUDA device, and says why. |
| **VRAM** | 4 GB free for the default model | See the table below. On a tight card, drop the compute type to `int8_float16`. |
| **Driver** | NVIDIA 527.41 or newer | What the bundled CUDA 12 libraries need. No CUDA Toolkit installation is required — the application carries its own DLLs. |
| **Disk** | ~4 GB | ~2.2 GB of CUDA, cuDNN and CTranslate2 libraries, plus the model (1.6 GB for `large-v3-turbo`). A build from source keeps its downloads too: plan for ~10 GB. |
| **Build tools** | Only to build from source | Visual Studio 2022 Build Tools with *Desktop development with C++* (MSVC, Windows SDK, CMake). The release archive needs none of it. |
| **Microphone** | Any input Windows can see | Picked in `Settings → Audio`, or left on the Windows default. |
| **Ollama** | Optional | Only for the AI cleanup hotkey. Everything else works without it. |

VRAM the model actually needs, measured with `beam_size 5` on a ~30 s window:

| Model | float16 | int8_float16 | int8 | Download |
| --- | --- | --- | --- | --- |
| `large-v3-turbo` (default) | 2.4 GB | 1.5 GB | 1.2 GB | 1.6 GB |
| `large-v3` | 3.2 GB | 1.9 GB | 1.6 GB | 3.1 GB |
| `medium` | 1.8 GB | 1.1 GB | 0.9 GB | 1.5 GB |
| `small` | 0.9 GB | 0.6 GB | 0.5 GB | 0.5 GB |

Cleanup runs an Ollama model on the same card, so it has to fit in what is left over.
`Settings → AI cleanup` works out what fits and offers to download it.

---

## Install

Two ways in: unzip the release archive, or build from a clone.

### Download the archive

Releases carry two archives: `LocalSTT-<version>-win64.zip` with the application and
its runtime, and `LocalSTT-model-large-v3-turbo.zip` with the speech model. They are
separate because together they are over the 2 GB GitHub allows per file.

1. Unzip `LocalSTT-<version>-win64.zip` anywhere.
2. Unzip `LocalSTT-model-large-v3-turbo.zip` into that folder, so that
   `models\ctranslate2\large-v3-turbo` sits next to `LocalSTT.exe`. The model does not
   change between releases: when updating, keep the `models` folder instead of
   downloading it again.
3. Run `start-localstt.vbs`.

Nothing to install, no Python, no build tools. Use the archives if you just want the
thing to work.

### Build from source

```powershell
git clone https://github.com/iFrosta/localSTT.git
cd localSTT
.\install.ps1
```

That is the whole thing. The installer stays inside the folder it is run from:

1. checks Windows, the GPU and the C++ build tools, and says how to install the tools
   if they are missing,
2. downloads the pinned dependencies into `native\`, each checked against its SHA-256:
   CTranslate2, the CUDA and cuDNN libraries, the model and the Silero voice activity
   model. Python wheels are only opened as ZIP archives for their DLLs; no Python runs,
3. compiles `LocalSTT.exe` (the tray app) and `localstt-cli.exe` (the same program for a
   console) into `native-install\`, bundles the runtime next to them and runs the
   native test suite,
4. runs the self-test.

Useful switches:

```powershell
.\install.ps1 -Autostart        # also start LocalSTT with Windows
.\install.ps1 -Model large-v3   # bundle another model
.\install.ps1 -SkipBuild        # reuse the build in native-install\
.\install.ps1 -SkipSelfTest     # skip the check at the end
```

The first run downloads several gigabytes; later runs reuse every file whose hash still
matches. If PowerShell refuses to run the script, allow scripts for this session:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
```

### Where it gets installed

By default LocalSTT runs from the folder you cloned into: portable, no admin, and
`git pull` followed by `.\install.ps1` upgrades it. To install it somewhere proper
instead, `-InstallTo` copies the finished application there, without the sources and
the build files:

```powershell
# Per user. No administrator, and this is the recommended one.
.\install.ps1 -InstallTo "$env:LOCALAPPDATA\Programs\LocalSTT"

# All users. Needs an elevated PowerShell.
.\install.ps1 -InstallTo "$env:ProgramFiles\LocalSTT"
```

The installed copy has the same layout as the release archive: the executables, their
DLLs, `models\`, `licenses\`, the files you edit and the scripts that run it.

If you do install for all users, everything still works: settings, history and logs
already live in `%APPDATA%\LocalSTT`, and an edit to `commands.json`, `dictionary.json`
or `cleanup-prompt.txt` from the settings window is written to a copy there rather than
failing against the read-only original.

One registry key is written, under `HKCU\Software\Classes\AppUserModelId`: the name
and icon Windows puts on LocalSTT's notifications. The uninstaller removes it. Nothing
else goes near the registry, and the folder can be moved or renamed afterwards — every
script finds itself. To undo it all, run the uninstaller **from the install folder**:

```powershell
.\uninstall.ps1           # stops it, removes autostart; in a clone, offers to delete the build and downloads
.\uninstall.ps1 -AppData  # also delete settings, history and logs
```

### Start it

```powershell
.\start-localstt.vbs   # tray only, no console
.\run-native.ps1       # the same, from PowerShell
.\run-dev.ps1          # localstt-cli.exe in this console
```

The launchers pass `--root` with their own folder, which is where `commands.json`,
`dictionary.json` and `cleanup-prompt.txt` are read from. Only one copy runs at a time;
stop it with `.\stop-localstt.ps1` or `Exit` in the tray menu.

The tray icon shows the state by colour: green ready, red recording or listening for a
command, amber transcribing or cleaning up. A click on it, left or right, opens the menu.

---

## Hotkeys

| Chord | What it does |
| --- | --- |
| `Ctrl+Win` | Dictation. Hold and release, or tap to start and tap again to stop. |
| `Ctrl+Shift+Win` | Dictation with AI cleanup before the text is delivered. |
| `Ctrl+Alt+Win` | Voice command. Nothing is typed. |
| any of the three | Stops whatever recording is running, whichever mode started it. |
| `Esc` | Cancels: nothing is transcribed, delivered or run. The audio is kept: see below. |
| `Ctrl+Alt+Shift+R` | Starts and stops a [conversation recording](#recording-a-conversation). `Esc` does not cancel it. |

Hold longer than `hotkey_tap_seconds` (0.45 s) and it behaves as push-to-talk; a shorter
tap toggles instead.

A cancelled recording is not lost. The last one (a second or longer) is kept, and the tray
menu offers **Transcribe the cancelled recording (18 s, 18:05)**. It is transcribed after
any dictation still in progress, in its own mode (a voice command as plain dictation, so
nothing is run), pasted where the cursor is, left on the clipboard and saved to history.
It is kept in `%APPDATA%\LocalSTT\cancelled\` across restarts, replaced by the next
cancel, and deleted once recovered or a day old.

A press starts a new recording whenever none is being recorded, also while the last one
is still being transcribed, cleaned up or pasted. The texts arrive in the order they were
recorded. A press that cannot start one (the model still loading, no microphone) is never
silent: the edges flash red, Windows plays its error sound, a notice says why and the log
has a line.

The chord that starts a recording sets its mode, and the mode stays. Other keys touched
while it runs change nothing: a stray Alt never turns a dictation into a voice command,
which takes its own chord pressed while nothing is recording. The one exception is
Shift completing `Ctrl+Shift+Win` within `hotkey_mode_grace_seconds` (0.2 s) of
`Ctrl+Win`, so a chord pressed key by key still becomes cleanup.

### The glow

While a dictation, cleanup or voice command is being recorded, a soft green glow runs
along the screen edges, so you see at once whether a recording started. A conversation
recording glows at half strength. If a press cannot start a recording, the edges flash
red for a second.

It is an ordinary window of LocalSTT's own: click-through, never focused, not in Alt+Tab,
and left out of screenshots, screen sharing and recordings (Windows 10 2004 and later).
Nothing is injected into other programs. It is drawn once per recording, so it costs
nothing while it stays up. Over a fullscreen game or presentation it stays off; a
browser, editor or terminal filling the screen keeps it, since that is where you dictate.

`Settings → General`: on or off, for conversations too, hiding over fullscreen apps, which
monitors (primary by default; other monitors, all or the one with the cursor) and the
colour (`#2BD67B`). `localstt-cli.exe --glow-test 3` shows it for three seconds.

### Changing them

`Settings → Hotkeys`. Click a field, press the combination, let go — the chord is
recorded by exactly the code that later has to recognise it.

- Any key can take part, not only modifiers. `F9` and `Ctrl+Alt+D` work as well as `Ctrl+Win`.
- The ✕ on the right of a field clears a binding, leaving that mode without a hotkey.
- Two modes cannot share a chord — saving says which two clash instead of applying it.
- A new chord takes effect on save. No restart.

They are stored in `config.json` as `hotkey_dictation`, `hotkey_cleanup`,
`hotkey_command`, `hotkey_cancel` and `hotkey_conversation`, in the form `"ctrl+shift+win"`.

One subtlety: cleanup is dictation *plus* `Shift`, so both chords match the same keys.
The recording starts on the first chord and the mode is settled once
`hotkey_mode_grace_seconds` (0.2 s) has passed — long enough for the rest of a chord
pressed as one gesture. Bindings that do not overlap are unaffected.

---

## Settings

Click the tray icon → `Settings`. Every field in `config.json` is
here, grouped, with `Open config.json` at the bottom for the ones a UI should not pretend
to own. Changing the model, compute type, recognition backend or API port needs a
restart; everything else applies on save.

![The General page](docs/images/settings-general.png)

| Page | Holds |
| --- | --- |
| **General** | Model, compute type, language, beam size, voice activity filter, update check, start with Windows, the recording glow, the version |
| **Audio** | Microphone, sample rate, input normalisation; for conversations the longest recording, whether its audio is kept, speaker labels, their names and how many other participants |
| **Hotkeys** | The five bindings, the tap threshold and the chord grace period |
| **Delivery** | Typing vs pasting, the clipboard setting, typing speed |
| **Voice commands** | Every command with whether it works on this machine, and the timings |
| **AI cleanup** | Which Ollama model, whether it fits in the VRAM left over, and a download button |
| **Dictionary** | Every term and replacement in `dictionary.json`, each with a Remove button |
| **History** | Off by default. On, every transcript is kept with its timestamp, for as long as `Keep history for` says: 1, 3, 7 (the default), 14 or 30 days, or forever; `Copy` on an entry, or a right-click on it, puts its full text on the clipboard |
| **Evaluation** | Recordings of recent dictations kept to compare models on your own voice: play each, correct what was misheard or confirm it, delete the rest ([more](#evaluation-your-own-test-set)) |
| **Performance** | How long the last dictation and cleanup took |
| **API** | Host and port |
| **Health** | The full self-test, re-runnable |
| **Advanced** | Recognition backend, model and voice activity model paths, the lists the dropdowns offer |

The microphone is a Windows `waveIn` device, saved as `native_microphone`. The
`microphone` number the Python version saves is kept but not used by the native app:
pick the device again, or leave it on the Windows default.

### Languages

`large-v3-turbo` is multilingual: one model, around a hundred languages, and the default
`auto` setting works out which one you are speaking on every dictation. Nothing needs
configuring for that — dictate in another language and it follows you.

The dropdown itself offers `auto`, `en` and `ru`, because pinning a language is a little
more accurate on short phrases and most people only ever use one or two. Any other code
works — add it to `allowed_languages` in `config.json` and it appears in the list:

```json
"allowed_languages": ["auto", "en", "de", "es"]
```

The same list bounds `auto`: detection answers with the most likely language the list
names, so speech in Russian with English names is never taken for, say, Japanese. With
only `auto` in the list, every language Whisper knows is possible.

Turbo is a distilled model, so on some languages it is a little behind `large-v3`. If
yours is one of them, switch the model in `Settings → General`; the trade is about a
gigabyte of VRAM and some speed.

---

## Delivery and the clipboard

![The Delivery page](docs/images/settings-delivery.png)

Two ways to get the text into the focused field:

- **Typewrite** (default, `Type as keystrokes`) — sends the characters as keystrokes
  through `SendInput`. Works in fields that refuse a paste, and needs no clipboard at all.
- **Paste** — puts the text on the clipboard and sends `Ctrl+V`. Instant for long text.

Both deliver the transcript once the recording ends. For text that appears while you are
still speaking, turn on [Type while speaking](#type-while-speaking).

**The clipboard is left alone by default.** Typing needs no clipboard, so whatever you
had copied is still there after dictating. Turn on `Leave the transcript in the
clipboard` (also in the tray under `Delivery`) if you want each transcript to end up
there as well. Paste delivery has to borrow the clipboard either way — with the setting
off, it puts the previous contents back afterwards.

The last transcript is always written to `%APPDATA%\LocalSTT\last-transcript.txt`,
whatever the clipboard setting says. With history on, any earlier one can be copied
again from `Settings → History`: each entry has a `Copy` button, and a right-click on
the entry offers the same.

---

### Type while speaking

Enable **Settings → Delivery → Type while speaking** for incremental dictation.
The switch saves immediately and applies to the next recording. Tap the dictation
shortcut (Ctrl+Win by default) to start and tap again to finish. Holding it still
records, but delivery waits for modifiers to be released.

Text is typed a sentence at a time, about two seconds after you finish each one. The
audio since the last typed sentence is decoded again about once a second, with the same
model and beam as a normal dictation. A sentence is typed once two decodes in a row agree
on it and a pause or more speech follows it. A sentence end is a period, question or
exclamation mark, or, where Whisper leaves the period out, as it often does in Russian,
a pause before a word that starts with a capital. That sentence's audio is then set
aside, and the next one is decoded from its own start with the typed text as context,
so the result stays as accurate as dictating it all at once. A sentence still going
after 20 seconds is typed up to a pause at a comma. A pause of a second and a half types
what has been said even without punctuation. Text already typed is never rewritten.
While live dictation runs, the GPU decodes about half the time.
With `large-v3` each decode takes longer: on an RTX 5090 a sentence is typed about 2.3 s
after it is said instead of 1.4 s with `large-v3-turbo`. `Settings → General → Model for
live typing` can keep live typing on `large-v3-turbo` while normal dictation uses
`large-v3`; both models then stay loaded (about 1.6 GB more video memory).
`localstt-cli.exe --simulate-live FILE` plays a recording through live dictation in
real time and reports what would be typed and when, for comparing with `--transcribe`.

Cancel stops future output and leaves text already typed in place. Cleanup dictation
still waits for the complete recording.

Keep the cursor in the same field. If focus moves to another window, typing stops;
the full transcript is copied to the clipboard at the end. Otherwise live typing
respects **Leave the transcript in the clipboard**.

Settings reset scrolling when changing sections; Save and Discard appear only while
there are unsaved changes. Background GPU checks, restarts and utility scripts do not
create console windows; a script command can opt in with `"show_console": true`.

## Recording a conversation

For a call, or someone talking through the speakers: `Ctrl+Alt+Shift+R` starts recording
what the computer plays together with your microphone, and the same chord stops it. The
whole recording is then transcribed, and the text is

- pasted into the window that had focus when you stopped, if it still has it,
- left on the clipboard,
- saved as `%APPDATA%\LocalSTT\conversations\YYYY-MM-DD_HH-MM-SS.txt`.

The tray menu has the same `Start conversation recording` and `Stop conversation
recording`. While it records, the icon stays red and its tooltip shows the time so far.

- **What is recorded.** The microphone dictation uses and the default output device
  through WASAPI loopback, side by side in a 16 kHz stereo WAV: left your microphone,
  right the computer. No driver or virtual audio device is needed. A device unplugged or switched mid-call is picked up again; its part
  is silence meanwhile, so the two sides stay in step.
- **Dictation keeps working** while a conversation records, and between the pieces of
  its transcription, which is decoded five minutes at a time.
- **Esc does not stop it.** The cancel key only cancels dictation, so an Esc pressed in
  some window during a call loses nothing. To throw a recording away, use `Discard
  conversation recording` in the tray menu; it asks first.
- **It stops by itself** after `Settings → Audio → Longest conversation recording` (180
  minutes by default) and is transcribed. Nobody pressed anything then, so the text goes
  to the clipboard and the file only, not into whatever window is in front.
- **The audio is not kept** by default. It is written to `conversations\` as it is
  recorded, so a crash does not lose it, and deleted once the text is saved. Turn on
  `Keep conversation audio` to keep the WAV. When transcription fails or recognises
  nothing, the WAV stays and the notification says where;
  `localstt-cli.exe --transcribe-conversation FILE` transcribes it later the same way.
- Dictionary replacements apply, as in dictation. The text is always pasted with
  `Ctrl+V`, whatever the delivery setting: typing a long transcript key by key would take
  minutes.

### Who said what

With `Settings → Audio → Label speakers` on (the default) the two tracks are transcribed
separately and merged into a dialogue in time order, one line per turn:

```text
[00:00] Я: Привет. Ты слышишь меня нормально?
[00:04] Собеседник: Да, слышу тебя хорошо. Как у тебя дела?
```

The saved file has the times; the pasted and copied text has the same lines without
them. The two names are settings too (`Your label`, `Other side's label`). Off, the
conversation is one block of text, as both sides heard together.

Your microphone is always you and the computer is always the other side, so this is only
as clean as the microphone is. **Use headphones.** From speakers the microphone hears the
other side as well; a sentence of yours that repeats the other side's words at the same
moment is taken for that echo and dropped, but only a clear repeat is, so some of their
words may still show up under your name. If one track fails to transcribe, the other is
still delivered and the recording is kept.

Several people on the other side are told apart by voice: `Собеседник 1`, `Собеседник 2`,
numbered as they first speak (`Settings → Audio → Other participants`). Auto guesses how
many there are and leans to fewer, so two very alike voices may stay one, and a person who
says only a few words is put with the voice they sound most like; with one person it is
plain `Собеседник`. `1` never splits them; `2`–`4` force that many. Sentences shorter than
about 1.5 s follow the turns around them and are the likeliest to land on the wrong person.
This runs on the CPU (sherpa-onnx with pyannote segmentation 3.0 and a CAM++ voice model,
about 3 s per minute of the other side's speech) and only on the computer's track. If it is
missing or fails, the other side is one `Собеседник` and nothing else changes.

`localstt-cli.exe --record-conversation 10` records 10 seconds into a WAV and reports what
each source delivered, to check the devices without the tray app.
`localstt-cli.exe --transcribe-conversation FILE --segments` also shows each track's
segments with their times and speakers; `--remote-speakers auto|1|2|3|4` overrides the
setting for that run.

The chord is changed in `Settings → Hotkeys` (`hotkey_conversation`). Windows has no
shortcut on `Ctrl+Alt+Shift+R`, and its R is kept from the focused window. It cannot share
keys with a dictation chord: a chord that contains another would fire both.

---

## Dictionary

Whisper mangles technical vocabulary, and it spells product names the way they sound
rather than the way they are written. `dictionary.json` addresses both:

```json
{
  "terms": ["CUDA", "cuDNN", "PostgreSQL"],
  "replacements": { "kuda": "CUDA", "postgres sequel": "PostgreSQL" }
}
```

- `terms` are given to the model as context, so it is likelier to spell them correctly.
  This is conditioning, not learning: Whisper's weights never change, and it remembers
  nothing between dictations. Whisper reads about 220 tokens of prompt; the term list
  may take 176 of them and sits at the start of every 30-second window, ahead of the
  text already transcribed, so a long dictation does not push it out. Order the list
  by importance (the [daily update](#daily-update) does it for you): terms past the
  budget are left out from the end, and the log names
  how many when you cross the line. When Russian is being recognised the list is
  introduced in Russian, which nudges Whisper to keep the names in Latin letters
  inside Russian text. A term that another one holds as a whole word (`Claude` in
  `Claude Code`) is not repeated in the prompt; both stay in the file.
- `replacements` are applied to the transcript afterwards, longest phrase first. This is
  the reliable half. If a word comes out wrong every time, fix it here rather than
  hoping a longer term list will help.

The file is re-read whenever it changes, so a new word takes effect on the **next
dictation** — no restart. The shipped one is a starting point; replace it with your own
vocabulary. An edited copy at `%APPDATA%\LocalSTT\dictionary.json` wins over the one in
the folder, so `git pull` cannot overwrite it.

To find your own vocabulary, let your dictation history propose it (it needs
`Keep a history of dictations` on, and Python 3, for example in WSL):

```powershell
python3 suggest_dictionary_terms.py --term tmux --term Kimi
```

It lists the words Whisper already writes in Latin letters, and the Cyrillic forms that
sound like a Latin word (`пиар` for PR, `коммит` for commit), each with a count. It
writes nothing; pick what belongs in `terms` or `replacements` yourself.

**Removing a word.** `Settings → Dictionary` lists every term and replacement with a
Remove button. A removed term is also added to `%APPDATA%\LocalSTT\dictionary-blocklist.txt`,
so the daily update below never adds it again. From a terminal the same is
`python3 update_dictionary_terms.py --remove WORD` (or `--remove-replacement PHRASE`;
`--list` shows both lists).

### Daily update

`update_dictionary_terms.py` keeps the term list in step with what you dictate. Once a
day it puts the terms in order of usefulness, so the 176 prompt tokens go to the words
you say and the ones Whisper gets wrong, and adds Latin-script names that came up at
least 5 times in at least 3 dictations of the last 7 days: acronyms (`RPC`), words with
digits or inner capitals (`USB3`, `SyncDev`) and names written with a capital in the
middle of a sentence. Ordinary lower-case words, anything in the blocklist, and Latin
spellings of a Russian word (`Zabral` for `забрал`) are skipped. Replacements are never
added.

Each term's score comes from the history, and is kept in
`%APPDATA%\LocalSTT\term-stats.json` so it remembers more than the 7 days of history:
every dictation is counted once, and everything counted halves every 30 days.

- **A mention** (the term in the recognised text) is worth 1.
- **A mention of a term you have replacements for** is worth 2. You wrote them because
  Whisper gets the word wrong, and the history keeps only the corrected text, so some of
  those mentions are fixed mishearings.
- **An error** is worth 4: a form of the term that Whisper wrote and nothing fixed. That
  is a Cyrillic word that sounds like it (`коммит` for commit, `пиары` for PR, as
  `suggest_dictionary_terms.py` finds them) or a Latin spelling that sounds the same but
  is written differently (`Claud`). The prompt is what keeps Whisper from mangling a
  word, so a term it keeps getting wrong gains more from a place than one it always
  spells right. Terms of several words, and short ones like `git`, have no error signal.

Terms listed under `"pinned"` in `dictionary.json` stay first, in that order, whatever
their score; add them by hand. The rest follow by score, ties in their current order, so
terms you have not said lately sink to the end. Your own terms are never removed: one
that sinks past the budget stays in the file and can come back. The ones it added are
listed under `auto_terms`, compete in the same ranking, go in only if they land inside
the budget, and go again once they are said less than twice in 7 days. The budget is
measured with the model's own tokenizer, as the app measures it, and a term another one
contains as a whole word (`Claude` in `Claude Code`) is still said once.
`Settings → Dictionary` lists the terms in this order but does not mark where the
budget ends; `--list` does.

Before each write `dictionary.json` is copied to `dictionary-backups\`, and every
change goes to `dictionary-changes.log`, both in `%APPDATA%\LocalSTT`. The app re-reads
the file before each dictation, so nothing needs restarting. It runs in WSL (python3);
`.\install-dictionary-update.ps1` schedules it daily at 13:00, a missed day runs at the
next sign-in, and `.\install-dictionary-update.ps1 -Remove` turns it off.
`python3 update_dictionary_terms.py --dry-run` shows what the next run would change and
the new order, split at the budget; `--list` shows every term's score, how often it was
said and got wrong, and whether it is in the prompt now. Each reorder is logged the same
way: the terms in the prompt and the ones out of it, with their scores.

---

## Evaluation: your own test set

Which model, beam or setting recognises *your* voice best is a question only your own
recordings answer. With `Settings → Evaluation → Keep recordings for evaluation` on (off by
default), LocalSTT keeps the audio of each dictation, live ones included, in
`%APPDATA%\LocalSTT\eval`: `<id>.wav` (16 kHz mono, exactly what recognition got) and
`<id>.json` (what was recognised, model, language, beam, voice filter, timings). The
newest 50 unchecked recordings are kept; older ones are deleted as new ones arrive.

To check them, open `Settings → Evaluation`. Each recording has `Play`, a field holding
what was recognised, and three buttons: correct the field and press `Save correction`,
press `Correct as is` when nothing was misheard, or `Delete` it (a cough, an accidental
tap). The correct text is saved next to the audio as `<id>.ref.txt`. Checked recordings
are not deleted by the limit; they stay until you delete them.

Then compare models on them, from the LocalSTT folder (Python 3, standard library only;
in WSL or Windows):

```
python3 eval_benchmark.py                                   # the configured model
python3 eval_benchmark.py --model large-v3 --model large-v3-turbo
python3 eval_benchmark.py --model large-v3 --beam-size 1 -v  # -v: each recording, reference and result
python3 eval_benchmark.py --live                             # through live dictation, in real time
```

It reports word and character error rates (case, punctuation and ё ignored), the same
for English terms inside Russian speech (words in Latin script), and speed. Whisper runs
through `localstt-cli.exe --transcribe-list`, with your dictionary and settings and
without touching `config.json` or the history. Other models (GigaAM, Parakeet, ...) plug
in as a small program in their own venv: see [eval_adapters](eval_adapters/README.md)
(adapters for GigaAM-v4, TinyASR and parakeet, and `compare_report.py`, a side-by-side
HTML report of all of them on every recording, checked or not).

---

## AI cleanup

`Ctrl+Shift+Win` transcribes and then rewrites the result with a local Ollama model
before delivering it: filler words out, punctuation in, meaning and language untouched.
Technical terms, paths, commands and code are explicitly left alone.

The model shares the GPU with Whisper, so the right one is whatever fits in the VRAM left
over. Let LocalSTT pick and download it:

```powershell
.\install-qwen-cleanup-model.ps1
```

To see the recommendation without changing anything:

```powershell
.\native-install\localstt-cli.exe --cleanup-model
```

To pick one yourself, adding `-Pull` if it still has to be downloaded:

```powershell
.\set-ollama-cleanup-model.ps1 -Model qwen3:4b-instruct -TimeoutSeconds 60
```

`Settings → AI cleanup` shows the same recommendation with a download button. Without
Ollama running, plain dictation is unaffected — only the cleanup hotkey needs it.

### Changing what cleanup does

The instructions the model is given live in `cleanup-prompt.txt`, and
`Settings → AI cleanup → Edit prompt` opens it. Rewrite it and the next dictation uses
the new wording — no restart. Ask for a different tone, translation into another
language, bullet points, a summary; the transcript is the user message and this file is
the system one.

Each dictation is a single stateless request to Ollama's `/api/chat`: one system message
holding this prompt, one user message holding the transcript. There is no conversation
and nothing is remembered between dictations, so the prompt is the only thing steering
the result.

An edited copy at `%APPDATA%\LocalSTT\cleanup-prompt.txt` wins over the one in the
folder. Empty the file to fall back to the built-in prompt.

---

## Voice commands

`Ctrl+Alt+Win` records, transcribes and matches against `commands.json`. Command mode
keeps listening and stops by itself as soon as something matches, so there is no need to
press the hotkey a second time:

- the running recording is transcribed every `command_poll_seconds` (0.9 s),
- an exact match runs immediately and ends the session,
- a wildcard match waits for `command_capture_silence_seconds` of silence first, so the
  captured text is the whole phrase and not half of it,
- if nothing matches, the session ends after `command_silence_timeout_seconds` of
  silence, or `command_listen_timeout_seconds` in total.

Set `command_auto_stop` to `false` (tray: `Command auto-stop`) for plain start/stop.

### Patterns

A command has to *open* the phrase, so chatter cannot trigger it. `lock the computer`
matches "Lock the computer." and "lock the computer please", but not "and then I said
lock the computer".

| Pattern | Matches |
| --- | --- |
| `lock the computer` | the phrase at the start of what was said |
| `add a task *` | the phrase at the start; the rest becomes the capture |
| `set a timer for * minutes` | a phrase around a capture |
| `*blackout` | anywhere in the sentence — opt-in, and easier to trigger by accident |

Order matters: the first command whose phrase opens the sentence wins, and
`open a terminal` also opens `open a terminal ubuntu`, so list the specific variants
before the general one.

### Command types

Only what is listed in `commands.json` can run. Speech never executes an arbitrary shell
command.

- **`process`** — an existing `.exe`, `.cmd`, `.bat`, `.ps1` or `.vbs` with a fixed
  argument list. `.ps1` runs through `pwsh.exe`, `.vbs` through `wscript.exe`.
- **`localstt`** — acts on the running app: `language`, `delivery` (`paste`/`typewrite`)
  or `repeat`, which delivers the last dictated text again.
- **`microsoft_todo`** — queued into `%APPDATA%\LocalSTT\todo-queue.jsonl` until
  Microsoft Graph is wired up.
- **`app_launch`** — opens whatever application the capture names, with no entry of its
  own.

Paths may use `%LOCALAPPDATA%`-style variables, or a bare executable name resolved
through `PATH`. A command may also declare what it needs:

| `requires` entry | Satisfied when |
| --- | --- |
| `path:C:\tools\Thing.exe` | that file exists |
| `exe:wsl.exe` | the name resolves through `PATH` |
| `appx:Microsoft.WindowsCalculator_8wekyb3d8bbwe` | that Store package is installed |
| `wsl:Ubuntu:htop` | `htop` is on the `PATH` inside the Ubuntu distro |

Commands whose target is missing are switched off automatically rather than failing when
spoken. `Settings → Voice commands` lists every command with the reason it is off, and
its toggle writes `"enabled": false` back into the file.

The shipped set is deliberately plain — lock, sleep, terminals, Notepad, Explorer, VS
Code, the `localstt` actions, a To Do capture and the catch-all launcher — and its
phrases are English. It is a starting point, not a vocabulary: a command may carry
phrases in as many languages as you like, since Whisper transcribes whichever one you
spoke.

```json
"patterns": ["lock the computer", "ordinateur verrouille", "sperr den rechner"]
```

Add your own, or put an edited copy in `%APPDATA%\LocalSTT\commands.json`, which wins
over the shipped one — that keeps your set out of git's way, and `git pull` can never
overwrite it.

### Launching applications

`app_launch` matches against every app the Start menu can open — desktop shortcuts, Store
packages and registered app ids alike, read from the shell's Applications folder. The index is cached in
`%APPDATA%\LocalSTT\app-index.json` and rebuilt daily, or on demand from
`Settings → Voice commands → Rebuild app index`.

Spoken names rarely match registered ones, so they are resolved through fuzzy matching,
transliteration (for dictation languages not written in the Latin alphabet) and an alias
file at `%APPDATA%\LocalSTT\app-aliases.json` (`Settings → Voice commands → Edit app names`):

```json
{ "chrome": "Google Chrome", "vs code": "Visual Studio Code" }
```

Results are logged to `%APPDATA%\LocalSTT\command-history.jsonl` (tray: `Command history`).

---

## HTTP API

The running app serves an OpenAI-compatible endpoint on `127.0.0.1:7777`, so other tools
can reuse the model that is already loaded.

```powershell
curl.exe -X POST http://127.0.0.1:7777/v1/audio/transcriptions `
  -F "file=@C:\path\sample.wav" `
  -F "model=large-v3-turbo" `
  -F "language=ru" `
  -F "response_format=json"
```

`language=auto` detects the language, `language=en` forces English. Or use the wrapper:

```powershell
.\transcribe-file.ps1 C:\path\sample.wav
```

`/health` and `/metrics` report the loaded model, the device, the version and the
timings. A request's `model` field does not swap the loaded model. Uploads are limited to
128 MiB, and there is no authentication: keep `api_host` on `127.0.0.1`.

---

## Self-test and health

LocalSTT tests itself every time it starts. It checks that the model loaded on a CUDA
device (and refuses a silent fall back to the CPU), the GPU and its VRAM, the
microphones, and whether Ollama answers and which cleanup model fits in what is left.
The self-test from the console also lists which voice commands this machine can run.

Only failures that make transcription impossible stop the app — a missing microphone or a
busy port are reported and it starts anyway. Run it any time from `Settings → Health`, or:

```powershell
.\run-diagnostics.ps1   # the self-test, without the tray app
.\health.ps1            # asks the running app instead
```

The last result is kept in `%APPDATA%\LocalSTT\preflight.json`.

---

## Updates

LocalSTT asks the GitHub releases API once a day whether a newer version has been
published, and says so in the tray if there is one. It is one `GET`; nothing about the
machine goes with it. The switch and a **Check now** button are on `Settings → General`,
and the footer of the settings window carries the installed version at all times — it
turns into a link to the new release when there is one.

Updating is manual, and depends on how it was installed: `git pull` and `.\install.ps1`
in a clone, or download the newer archive from
[Releases](https://github.com/iFrosta/localSTT/releases) and unzip it over the folder.
Settings and history live outside the folder, so neither loses them. The version comes
from one place, `localstt\__init__.py`, which the build reads.

---

## Autostart

`Settings → General → Start with Windows` adds or removes a shortcut to `LocalSTT.exe`
in the Startup folder and takes effect immediately. From a console:

```powershell
.\install-autostart.ps1
.\uninstall-autostart.ps1
```

---

## Files and folders

Everything the app writes lives in `%APPDATA%\LocalSTT`, never in the install folder:

| Path | What |
| --- | --- |
| `config.json` | Every setting |
| `logs\localstt-native.log` | The application log |
| `last-transcript.txt` | The most recent transcript |
| `history.jsonl` | Dictation history, if you turn it on; entries older than `Keep history for` (7 days by default) are deleted |
| `command-history.jsonl` | What voice commands did |
| `performance.json` | Timings for the last dictation |
| `conversations\` | Transcripts of conversation recordings, and their audio until it is transcribed, or for good when kept |
| `eval\` | Audio of recent dictations and the correct text you gave them ([Evaluation](#evaluation-your-own-test-set)) |
| `preflight.json` | The last self-test result |
| `update-check.json` | When updates were last checked, and the answer |
| `app-index.json`, `app-aliases.json` | The launcher's index and your name overrides |
| `commands.json`, `dictionary.json`, `cleanup-prompt.txt` | Optional. Override the copies in the install folder |

The model lives with the application, in `models\` next to the executables
(`native-install\models\` in a clone), so deleting the folder removes it. Setup reuses a
matching model already in the Hugging Face cache instead of downloading it again.

---

## How it is built

One C++20 program, built twice: `LocalSTT.exe` without a console for the tray, and
`localstt-cli.exe` with one for scripts (`--transcribe`, `--transcribe-list`, `--simulate-live`, `--type`, `--serve`, `--self-test`,
`--devices`, `--cleanup-model`; `--help` lists them). The sources are in `native\`:

| File | What |
| --- | --- |
| `main.cpp` | Startup, the keyboard hook, the recording sessions, delivery, the HTTP API |
| `ui.cpp` | Tray icon and menu, notifications, the settings window, drawn in the Windows 11 style |
| `engine.cpp`, `ct2.cpp` | Recognition: CTranslate2 (default) or the optional whisper.cpp backend; Ollama cleanup |
| `features.cpp`, `tokenizer.cpp` | Whisper's log-mel features and tokenizer, matched against the original implementation |
| `live_dictation.cpp` | Type while speaking: which words are stable enough to type |
| `platform.cpp` | Microphone capture, `SendInput`, the clipboard, audio file decoding |
| `hotkeys.cpp` | Key names, chord parsing and matching, the hotkey conflict check |
| `dictionary.cpp` | `dictionary.json` and `cleanup-prompt.txt`, re-read when they change |
| `commands.cpp` | Voice command matching, the allowlist and the app index |
| `updates.cpp` | The GitHub releases check |
| `common.cpp` | `config.json`, logging, where the editable files are read from |

`native\setup.ps1` fetches the pinned dependencies listed in `native\dependencies.json`;
`native\build.ps1` configures CMake into `build-native\`, compiles, copies the runtime
into `native-install\` and runs the tests. `native\README.md` has the details, including
building by hand and the GPU tests.

`config.json` is shared with the Python version, under the same names. The native app
keeps every setting it does not know; the Python version drops the native-only ones
(`native_microphone`, `native_backend` and the model path overrides) when it saves, and
they return to their defaults.

---

## Dependencies

Fetched by `native\setup.ps1`, pinned by version and SHA-256 in
`native\dependencies.json`; their licenses ship in `licenses\`.

| Component | For |
| --- | --- |
| CTranslate2 4.8.2 | Speech recognition, called from C++ |
| cuBLAS, cuDNN, NVRTC (CUDA 12) | The GPU runtime CTranslate2 needs |
| Whisper `large-v3-turbo` (CTranslate2 format) | The model |
| Silero VAD | The voice activity filter |
| whisper.cpp | The optional second backend (`Settings → Advanced`) |
| nlohmann/json, cpp-httplib | `config.json` and the other files; the HTTP API and Ollama |
| sherpa-onnx 2.0.4 with ONNX Runtime, pyannote segmentation 3.0, 3D-Speaker CAM++ | Telling the other participants of a conversation apart (CPU, about 56 MB) |
| MSVC runtime | Shipped next to the executables, so no redistributable is needed |

Everything else is Windows itself: Media Foundation decodes audio files, `waveIn` records
the microphone, WinHTTP asks GitHub about updates.

**Optional**

| | What it adds | Without it |
| --- | --- | --- |
| [Ollama](https://ollama.com) and a small instruct model | The `Ctrl+Shift+Win` cleanup pass | Plain dictation is unaffected |
| Windows Terminal (`wt.exe`) | The shipped terminal voice commands | Those commands switch themselves off |

---

## The Python version

LocalSTT started as a Python application, and that version is still in `localstt\` and
remains maintained on the `main` branch. On this branch it is the fallback: stop the
native app first (both use the same hotkeys and port), then

```powershell
.\run-python-legacy.ps1
```

It needs the virtual environment that `install.ps1` on `main` creates. Neither version
deletes the other's files, and the version number in `localstt\__init__.py` is shared.

---

## Does it run on macOS or Linux?

Apple Silicon Macs can run the menu bar app in `macos/`. It uses whisper.cpp with Metal, captures the microphone with AVFoundation, and inserts text into the focused editor. The first release targets macOS 14 or later. [Installation and permissions](macos/README.md#install-on-macos)

The Windows application uses CTranslate2 and Win32. Linux support would require a desktop integration for microphone capture, shortcuts and text delivery.

---

## Privacy

- Audio never leaves the machine. Recognition is local; cleanup talks to Ollama on
  `127.0.0.1`.
- Two things reach the network, and nothing else: the dependencies and the model are
  downloaded when you build (the release archive already has them), and — once a day —
  the GitHub releases API is asked whether a newer version exists. The update check sends nothing about the machine, but GitHub
  sees the request and therefore the address it came from. Turn it off in
  `Settings → General → Check for updates`, or set `update_check_enabled` to `false`.
  Pulling an Ollama model is a third, and only when you ask for it.
- Dictation history is **off** by default. With it on, every transcript is stored in
  plain text in `%APPDATA%\LocalSTT\history.jsonl` and deleted after 7 days
  (`Settings → History → Keep history for`: 1 to 30 days, or forever). The cleanup runs
  when LocalSTT starts, every hour and when the setting is saved, and it also clears
  entries left over from a time history was on.
- Recordings for evaluation are **off** by default. When turned on in `Settings →
  Evaluation`, the audio of the last 50 dictations, and any you checked, stays in
  `%APPDATA%\LocalSTT\eval` until deleted; delete the folder to remove what was kept.
- A conversation is recorded only from its hotkey or the tray menu, and the tray icon
  stays red while it is. Its transcript stays in `%APPDATA%\LocalSTT\conversations` until
  you delete it; the audio is deleted after transcription unless you keep it.
- The clipboard is left alone by default.
- Voice commands can only run what is listed in `commands.json`. Speech never executes an
  arbitrary shell command.

---

## License

MIT — see [LICENSE](LICENSE).
