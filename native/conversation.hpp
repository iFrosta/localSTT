#pragma once
#include "common.hpp"
#include "live_dictation.hpp"
#include <functional>
#include <mmsystem.h>
#include <mmreg.h>
#include <cstdint>
#include <cstdio>
#include <ctime>
#include <vector>

// Conversation recording: the microphone and the computer's sound, captured side by side
// on one timeline and streamed to a 16 kHz stereo WAV (left: microphone, right: computer),
// then transcribed track by track and merged into a dialogue with speaker labels.
// This header holds the parts that need no audio device or model, so they can be tested.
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

// One sample of a downmix: the sum, passed through unchanged up to 0.8 and bent smoothly
// toward 1 above it, so two loud voices at once never clip hard.
float mix_sample(float a, float b);
// The two sources kept apart as they arrive. take() returns interleaved frames (source 0,
// source 1) of what both have delivered; with final set, the shorter source is padded
// with silence and everything is returned.
class ConversationTracks {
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

// A 16 kHz 16-bit WAV, mono or stereo, written as the recording goes. The header is
// rewritten every few seconds, so a file left behind by a crash still opens.
class WavWriter {
public:
    WavWriter() = default;
    ~WavWriter();
    WavWriter(const WavWriter&) = delete;
    WavWriter& operator=(const WavWriter&) = delete;
    void open(const fs::path& path, unsigned channels = 1);
    // `frames` frames of interleaved samples.
    void write(const float* interleaved, std::size_t frames);
    void update_header();
    void close();
    unsigned long long frames() const { return frames_; }
private:
    std::FILE* file_ = nullptr;
    unsigned channels_ = 1;
    unsigned long long frames_ = 0;
};
// For files WavWriter wrote (16 kHz 16-bit PCM, one or two channels).
struct WavShape { unsigned channels = 0; unsigned long long frames = 0; };
WavShape wav_shape(const fs::path& path);
// A range of frames as mono: one channel (0 or 1; a mono file has only one), or with
// channel -1 the downmix of both.
std::vector<float> read_wav(const fs::path& path, unsigned long long offset, std::size_t count, int channel = -1);

// A stretch of one speaker's speech, in seconds from the start of the recording.
struct Segment { int speaker = 0; double start = 0, end = 0; std::wstring text; };
// Words with times (the recogniser's word alignment, relative to the piece) to segments:
// a new one after each sentence, after a pause of `pause` seconds, or at a comma once a
// segment is `longest` seconds long. A word longer than its letters allow (the aligner
// gives the silence before a word to the word) starts later. offset: where the piece began.
std::vector<Segment> segments_from_words(const std::vector<Word>& words, int speaker, double offset, double pause = .8, double longest = 30);
// The share of `text`'s words found in `reference`, each reference word used once; words of
// four letters or more match with small spelling differences. Case, ё/е and punctuation
// are ignored. 0 for an empty text.
double text_similarity(std::wstring_view text, std::wstring_view reference);
std::size_t word_count(std::wstring_view text);
// RMS of the microphone and of the computer sound over a span of seconds.
using TrackLevels = std::function<std::pair<double, double>(double start, double end)>;
// Without headphones the microphone hears the speakers, so the other side's words come back
// in the microphone's transcript. A microphone segment is dropped when it overlaps the other
// side's speech and says the same words: three or more words and at least 75 % of them, or
// at least 50 % when the levels show an echo (the computer sound loud, the microphone no
// louder than it), or every word of a short one with that echo. Anything less is kept: a
// repeated phrase is better than a lost one. dropped counts what was removed.
std::vector<Segment> drop_echo(std::vector<Segment> mine, const std::vector<Segment>& theirs, const TrackLevels& levels = {}, std::size_t* dropped = nullptr);
// Both speakers' segments in time order, consecutive segments of one speaker joined into a
// single turn.
std::vector<Segment> merge_dialogue(std::vector<Segment> first, const std::vector<Segment>& second);
// One line per turn, "\r\n" between them: "[04:07] Label: text" with timestamps, else
// "Label: text". labels[speaker] names each speaker.
std::wstring format_dialogue(const std::vector<Segment>& turns, const std::vector<std::wstring>& labels, bool timestamps);
// "04:07", or "1:02:03" from an hour on.
std::string clock_label(double seconds);

// "2026-12-27_14-05-09": the file name of a conversation, from the local time it began.
std::string conversation_name(std::time_t when);
// "4:07", "1:02:03".
std::string elapsed_label(double seconds);
}
