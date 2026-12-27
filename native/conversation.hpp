#pragma once
#include "common.hpp"
#include <mmsystem.h>
#include <mmreg.h>
#include <cstdint>
#include <cstdio>
#include <ctime>
#include <vector>

// Conversation recording: the computer's sound and the microphone, captured side by side,
// mixed into one 16 kHz mono track and streamed to a WAV file, then transcribed whole.
// This header holds the parts that need no audio device, so they can be tested.
namespace localstt {
constexpr unsigned conversation_rate = 16000;

// How a capture device delivers samples: interleaved frames of `channels` samples, each
// `container_bytes` wide. 24-bit audio may come packed (3 bytes) or in a 32-bit container.
enum class SampleType { float32, pcm16, pcm24, pcm32 };
struct StreamFormat {
    unsigned rate = 0, channels = 0, container_bytes = 0;
    SampleType type = SampleType::float32;
};
// Reads WAVE_FORMAT_PCM, WAVE_FORMAT_IEEE_FLOAT and WAVE_FORMAT_EXTENSIBLE with either
// subformat. Throws for anything else, naming what it got.
StreamFormat stream_format(const WAVEFORMATEX& format);
// Interleaved frames to mono: the average of the channels, appended to out.
void to_mono(const void* data, std::size_t frames, const StreamFormat& format, std::vector<float>& out);

// Streaming sample-rate conversion with a windowed-sinc low-pass, for any pair of rates
// (48000, 44100, 96000, 8000 ... to 16000). Output keeps coming as input arrives; flush()
// emits what the filter still holds at the end.
class Resampler {
public:
    Resampler(unsigned from, unsigned to);
    void process(const float* input, std::size_t count, std::vector<float>& out);
    void flush(std::vector<float>& out);
    unsigned from() const { return from_; }
private:
    unsigned from_, to_, up_, down_;
    std::size_t half_;
    std::vector<float> taps_;      // up_ phases of 2 * half_ + 1 taps each.
    std::vector<float> history_;   // Input from absolute index base_.
    unsigned long long base_ = 0, next_ = 0; // next_: the next output index.
};

// Keeps one capture stream on the wall clock, in 16 kHz frames. A device that delivers
// nothing (loopback while nothing plays, a microphone that drops out) gets silence for
// the gap, so the two streams stay aligned; one whose packets run ahead of their
// timestamps loses the excess.
class StreamAligner {
public:
    struct Plan { std::size_t silence = 0, drop = 0; };
    explicit StreamAligner(double tolerance_seconds = .06, double idle_seconds = .5);
    // A packet of `count` frames (already at 16 kHz) whose first frame was captured `at`
    // seconds after the recording began; NaN when the device gave no usable time. Returns
    // the silence to insert before it and how many of its first frames to drop.
    Plan packet(std::size_t count, double at);
    // No packet: once the stream has been quiet for idle_seconds, the silence that brings it
    // up to `now - lag`. Zero while packets are still arriving.
    std::size_t idle(double now, double lag = .05);
    // At the end: the silence that brings the stream up to `now`.
    std::size_t finish(double now);
    unsigned long long frames() const { return frames_; }
private:
    double tolerance_, idle_, last_end_ = 0;
    unsigned long long frames_ = 0;
    bool filled_ = false;
};

// One sample of the mix: the sum, passed through unchanged up to 0.8 and bent smoothly
// toward 1 above it, so two loud voices at once never clip hard.
float mix_sample(float a, float b);
// Two sources mixed as they arrive. take() returns the frames both have delivered; with
// final set, the shorter source is padded with silence and everything is returned.
class ConversationMix {
public:
    void push(int source, const float* samples, std::size_t count);
    void silence(int source, std::size_t count);
    std::vector<float> take(bool final = false);
    std::size_t pending(int source) const { return sources_[source].size(); }
private:
    std::vector<float> sources_[2];
};

// Quiet recordings are amplified up to `peak`, by at most `max_gain`, as dictation does.
void normalize_peak(std::vector<float>& samples, double peak, double max_gain);
// Where to end a piece of a long recording: the middle of the quietest 0.5 s between
// samples `from` and `to`, so a cut falls in a pause rather than inside a word.
std::size_t quiet_cut(const float* samples, std::size_t count, std::size_t from, std::size_t to);

// A 16 kHz mono 16-bit WAV written as the recording goes. The header is rewritten every
// few seconds, so a file left behind by a crash still opens.
class WavWriter {
public:
    WavWriter() = default;
    ~WavWriter();
    WavWriter(const WavWriter&) = delete;
    WavWriter& operator=(const WavWriter&) = delete;
    void open(const fs::path& path);
    void write(const float* samples, std::size_t count);
    void update_header();
    void close();
    unsigned long long samples() const { return samples_; }
private:
    std::FILE* file_ = nullptr;
    unsigned long long samples_ = 0;
};
// For files WavWriter wrote (16 kHz mono 16-bit PCM): how many samples, and a range of them.
unsigned long long wav_samples(const fs::path& path);
std::vector<float> read_wav(const fs::path& path, unsigned long long offset, std::size_t count);

// "2026-12-27_14-05-09": the file name of a conversation, from the local time it began.
std::string conversation_name(std::time_t when);
// "4:07", "1:02:03".
std::string elapsed_label(double seconds);
}
