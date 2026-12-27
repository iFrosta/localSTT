#include "settings_fields.hpp"
#include <cmath>
#include <sstream>
#include <stdexcept>

namespace localstt {
const std::vector<std::vector<Field>>& settings_fields() {
    static const std::vector<std::vector<Field>> fields = {
        {{"model",L"Whisper model","choice",0,0,L"large-v3-turbo|large-v3|medium",L"Larger models are more accurate and need more VRAM. Restart required."},{"live_model",L"Model for live typing","choice",0,0,L"|large-v3-turbo|large-v3|medium",L"Type while speaking decodes the audio again about once a second, so a smaller model keeps up better. Both models stay loaded. Restart required."},{"compute_type",L"Compute type","choice",0,0,L"float16|int8_float16|int8|float32",L"int8_float16 halves the memory the weights take. Restart required."},{"language",L"Language","choice",0,0,L"ru|en|auto",L"Language Whisper is told to expect."},{"beam_size",L"Beam size","int",1,20,L"",L"Higher is slightly more accurate and slower."},{"vad_filter",L"Voice activity filter","bool",0,0,L"",L"Drops silence before transcription."},{"update_check_enabled",L"Check for updates","bool",0,0,L"",L"Asks GitHub once a day whether a newer release exists. One request, and nothing about this machine is sent, but GitHub does see that it was made."}},
        {{"native_microphone",L"Microphone","microphone",-1,65535,L"",L"Choose an input device, or use the Windows default."},{"sample_rate",L"Sample rate","int",16000,16000,L"",L"Whisper uses 16000 Hz mono audio."},{"input_normalize_peak",L"Normalise peak","number",0,1,L"",L"Quiet microphones are amplified up to this peak. 0 disables it."},{"input_max_gain",L"Maximum gain","number",1,100,L"",L"Ceiling for that amplification."},{"conversation_max_minutes",L"Longest conversation recording","int",1,720,L"",L"Minutes. A conversation recording stops by itself after this and is transcribed; the text then goes only to the clipboard and the file."},{"conversation_keep_audio",L"Keep conversation audio","bool",0,0,L"",L"Keeps the WAV next to the transcript in %APPDATA%\\LocalSTT\\conversations. Off, it is deleted once the text is saved. It is always kept when transcription fails or recognises nothing."},{"conversation_speaker_labels",L"Label speakers","bool",0,0,L"",L"The microphone and the computer's sound are transcribed separately and merged into a dialogue, one line per turn; the saved file also has the time of each. Off, the conversation is one block of text. Clean only with headphones: from speakers the microphone also hears the other side, and only clear repeats are removed."},{"conversation_label_me",L"Your label","text",0,0,L"",L"Speech from your microphone."},{"conversation_label_other",L"Other side's label","text",0,0,L"",L"Speech from the computer: the other participants of a call."}},
        {{"hotkey_dictation",L"Dictation","hotkey",0,0,L"",L"Hold to talk, or tap to start and tap again to stop. Whichever chord started a recording, any of them stops it."},{"hotkey_cleanup",L"Dictation with cleanup","hotkey",0,0,L"",L"Runs the transcript through the local Ollama model before delivering it."},{"hotkey_command",L"Voice command","hotkey",0,0,L"",L"Nothing is typed; what was said is matched against commands.json."},{"cancel_on_escape",L"A key cancels a recording","bool",0,0,L"",L"Nothing is transcribed, delivered or run."},{"hotkey_cancel",L"Cancel key","hotkey"},{"hotkey_conversation",L"Conversation recording","hotkey",0,0,L"",L"Press once to record the computer's sound and your microphone, again to stop. The whole recording is then transcribed, pasted, copied to the clipboard and saved as a text file. The cancel key does not stop it."},{"hotkey_tap_seconds",L"Tap threshold","number",0.1,3,L"",L"Holding the hotkey longer than this makes it push-to-talk."},{"hotkey_mode_grace_seconds",L"Chord grace period","number",0,1,L"",L"How long to wait for the rest of the chord before deciding the mode. A chord that extends another one has to be complete within this."}},
        {{"live_dictation",L"Type while speaking","bool",0,0,L"",L"Tap the dictation shortcut to start and again to finish. Each sentence is typed about two seconds after you finish saying it, as accurately as a normal dictation; nothing typed is rewritten. While the shortcut is held down nothing is typed. Applies immediately. Cancel stops future output; text already typed stays. AI cleanup waits until the end."},{"delivery_method",L"How text is delivered","choice",0,0,L"paste|typewrite",L"Used once the recording ends. Paste is instant; typing works in fields that block paste. Neither shows text while you speak: that is Type while speaking, above."},{"copy_to_clipboard",L"Leave the transcript in the clipboard","bool",0,0,L"",L"Off by default: typing the text needs no clipboard, so whatever you had copied stays there. Paste delivery borrows the clipboard either way and puts the old contents back."},{"paste_restore_delay_seconds",L"Clipboard restore delay","number",0,10,L"",L"How long to wait before putting the previous clipboard back."},{"typewrite_interval_seconds",L"Typing interval","number",0,1,L"",L"Pause between bursts of 128 characters, in seconds."}},
        {{"commands_enabled",L"Voice commands","bool"},{"command_auto_stop",L"Stop when a command is recognised","bool"},{"command_poll_seconds",L"Recognition interval","number",0.2,10},{"command_listen_timeout_seconds",L"Listening timeout","number",1,300},{"command_silence_timeout_seconds",L"Silence timeout","number",0.2,60},{"command_capture_silence_seconds",L"Silence before a capture ends","number",0.1,10},{"command_min_audio_seconds",L"Minimum audio length","number",0.1,10},{"command_silence_rms",L"Silence threshold (RMS)","number",0.00001,1}},
        {{"ollama_model",L"Cleanup model","nullable",0,0,L"",L"Runs on the same GPU as Whisper, so it has to fit in what is left. Empty selects automatically."},{"ollama_base_url",L"Ollama address","text"},{"ollama_timeout_seconds",L"Request timeout","number",1,600,L"",L"Maximum time to wait for cleanup, in seconds."}},
        {},
        {{"history_enabled",L"Keep a history of dictations","bool",0,0,L"",L"Records every transcript with its date and time. Off by default."},{"history_keep",L"Keep history for","choice",0,0,L"1d|3d|7d|14d|30d|forever",L"Older entries are deleted when LocalSTT starts and every hour after, and right away when this is saved."}},
        {{"eval_recording",L"Keep recordings for evaluation","bool",0,0,L"",L"Saves the audio of each dictation, live ones included, with what was recognised, in %APPDATA%\\LocalSTT\\eval. Check them below, then compare models on your own voice with eval_benchmark.py. Applies to the next dictation."},{"eval_keep",L"Unchecked recordings to keep","int",1,1000,L"",L"The oldest unchecked recording is deleted when a new one would exceed this. Checked ones stay until you delete them."}},
        {{"performance_tracking",L"Measure performance","bool",0,0,L"",L"Records how long the last dictation and cleanup took."}},
        {{"api_host",L"Host","text",0,0,L"",L"Restart required."},{"api_port",L"Port","int",1,65535,L"",L"OpenAI-compatible endpoint for other tools. Restart required."}},
        {},
        {{"native_backend",L"Recognition backend","choice",0,0,L"ctranslate2|whisper.cpp",L"CTranslate2 uses the original recognition engine. Restart required."},{"native_ct2_model_path",L"CTranslate2 model folder","text",0,0,L"",L"Leave empty to use the selected model. Restart required."},{"device",L"Compute device","choice",0,0,L"cuda|cpu",L"Restart required."},{"native_model_path",L"Model file override","text",0,0,L"",L"Leave empty to use the selected Whisper model. Restart required."},{"native_vad_path",L"Voice activity model override","text",0,0,L"",L"Leave empty to use the included Silero model."},{"allowed_models",L"Allowed models","array",0,0,L"",L"Comma-separated model names."},{"allowed_languages",L"Allowed languages","array",0,0,L"",L"Comma-separated language codes."},{"preferred_ollama_cleanup_models",L"Preferred cleanup models","array",0,0,L"",L"Tried in this order when cleanup model is automatic."},{"channels",L"Audio channels","int",1,1,L"",L"Native capture uses mono audio."}}
    };
    return fields;
}
std::wstring display_value(const Json& value) {
    if (value.is_null()) return {};
    if (value.is_string()) return wide(value.get<std::string>());
    if (value.is_array()) { std::wstring result; for (const auto& item:value) { if (!result.empty()) result += L", "; result += item.is_string()?wide(item.get<std::string>()):wide(item.dump()); } return result; }
    return wide(value.dump());
}
Json parse_field(const Field& field, std::wstring_view text) {
    const std::string kind = field.kind;
    auto value = utf8(trim(std::wstring(text)));
    if (kind == "nullable") return value.empty() ? Json() : Json(value);
    if (kind == "array") {
        Json result = Json::array(); std::istringstream stream(value); std::string part;
        while (std::getline(stream, part, ',')) { part = utf8(trim(wide(part))); if (!part.empty()) result.push_back(part); }
        return result;
    }
    if (kind == "int" || kind == "number") {
        size_t used = 0; double number;
        try { number = std::stod(value, &used); } catch (...) { throw std::runtime_error(std::string(field.key) + ": enter a number"); }
        if (used != value.size() || !std::isfinite(number) || number < field.minimum || number > field.maximum || (kind == "int" && std::floor(number) != number))
            throw std::runtime_error(std::string(field.key) + ": value is outside the allowed range");
        if (kind == "int") return static_cast<int>(number);
        return number;
    }
    return value;
}
}
