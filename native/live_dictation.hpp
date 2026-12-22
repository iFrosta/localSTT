#pragma once
#include <chrono>
#include <condition_variable>
#include <functional>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace localstt {

std::wstring normalize_ellipses(std::wstring_view text);

struct Word {
    std::wstring text;
    double start, end;
};

struct Hypothesis {
    std::vector<Word> words;
    std::wstring text;
};

struct AudioWindow {
    std::vector<float> mono;
    int sample_rate;
    bool trailing_pause;
    bool reached_tail;
    // Seconds of silence at the end of the window, when it reaches the end of the audio.
    double trailing_silence = 0;
    // RMS below which a 20 ms frame counts as silence (command_silence_rms).
    double silence_rms = 0.008;
};

// The recorder supplies an immutable snapshot, so audio arriving during ASR
// remains available for the next window. An empty final snapshot ends the run.
// recognize is the only part that knows the model: live_recognition (main.cpp) binds it to
// Whisper, with live_model when set. A streaming model with its own stable output would
// replace LiveDictation's agreement logic but keep capture, correct and deliver.
struct LiveIO {
    std::function<AudioWindow(double offset, double maximum_seconds)> capture;
    std::function<Hypothesis(const AudioWindow&)> recognize;
    std::function<std::wstring(std::wstring)> correct;
    std::function<std::size_t(std::wstring_view)> deliver;
};

// Types whole sentences while the speaker talks. The audio since the last commit is decoded
// again about once a second; a sentence is typed once two decodes in a row agree on it
// (LocalAgreement-2, as in whisper_streaming) and it is followed by more speech or a pause.
// Its audio is then dropped, so the next decode starts at a sentence start like a normal
// dictation does, with the committed text as context. Nothing typed is ever retyped.
class LiveDictation {
public:
    static constexpr double maximum_window = 25.0;
    // Silence at the end of the audio that counts as the speaker pausing: it confirms a
    // sentence end in the last decoded word.
    static constexpr double pause_seconds = 0.65;
    // A pause this long in the audio before a capitalised word marks a sentence that Whisper
    // wrote without a period.
    static constexpr double sentence_pause_seconds = 0.15;
    // A pause this long commits what two decodes agree on even without punctuation.
    static constexpr double long_pause_seconds = 1.5;
    // With no sentence end in this much audio, the agreed text is committed up to a comma.
    static constexpr double long_sentence_seconds = 20.0;
    // Beam width for live decoding; 0 uses beam_size from config.json like dictation does.
    static constexpr int beam = 0;
    // run() owns one worker thread. stop() and cancel() may be called by the UI.
    void run(const LiveIO& io, std::chrono::milliseconds poll = std::chrono::milliseconds(900));
    void stop();
    void cancel();
    // Read these after the worker has returned.
    const std::wstring& text() const { return text_; }
    double offset() const { return offset_; }
    // End of the last committed word in the audio, in seconds; offset() lies after it.
    double spoken() const { return spoken_; }
    std::size_t delivered() const { return delivered_; }

private:
    std::mutex mutex_;
    std::condition_variable changed_;
    bool stopping_ = false;
    bool cancelled_ = false;
    std::wstring text_;
    bool pending_ellipsis_ = false;
    std::size_t delivered_ = 0;
    double offset_ = 0, spoken_ = 0;
    std::vector<Word> previous_;
    // After a cut inside a sentence: the next word as the decode that heard the whole sentence wrote it.
    std::optional<std::wstring> continued_;
    void accept(Hypothesis result, const AudioWindow& window, double duration, bool flush, const LiveIO& io);
    void append(std::wstring_view part);
    void deliver(const LiveIO& io);
};
}
