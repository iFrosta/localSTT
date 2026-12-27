#include "conversation.hpp"
#include <algorithm>
#include <cmath>
#include <cstring>
#include <numeric>
#include <stdexcept>

namespace localstt {
namespace {
constexpr double pi = 3.141592653589793;
// The KSDATAFORMAT_SUBTYPE_PCM and _IEEE_FLOAT GUIDs, spelled out so this file needs no
// kernel-streaming headers.
const GUID pcm_subtype = {0x00000001, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}};
const GUID float_subtype = {0x00000003, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}};
void put16(unsigned char* at, unsigned value) { at[0] = value & 255; at[1] = (value >> 8) & 255; }
void put32(unsigned char* at, unsigned long value) { put16(at, value & 65535); put16(at + 2, (value >> 16) & 65535); }
unsigned long get32(const unsigned char* at) { return at[0] | (at[1] << 8) | (at[2] << 16) | (static_cast<unsigned long>(at[3]) << 24); }
unsigned get16(const unsigned char* at) { return at[0] | (at[1] << 8); }
struct File {
    std::FILE* f = nullptr;
    explicit File(const fs::path& path) { if (_wfopen_s(&f, path.c_str(), L"rb")) f = nullptr; }
    ~File() { if (f) std::fclose(f); }
};
// Where the samples of a WavWriter file begin, after checking it is one.
long long wav_data_offset(std::FILE* f) {
    unsigned char header[12];
    if (std::fread(header, 1, 12, f) != 12 || std::memcmp(header, "RIFF", 4) || std::memcmp(header + 8, "WAVE", 4))
        throw std::runtime_error("Not a WAV file");
    bool format_ok = false;
    for (;;) {
        unsigned char chunk[8];
        if (std::fread(chunk, 1, 8, f) != 8) throw std::runtime_error("WAV file has no audio data");
        const unsigned long size = get32(chunk + 4);
        if (!std::memcmp(chunk, "fmt ", 4)) {
            unsigned char fmt[16];
            if (size < 16 || std::fread(fmt, 1, 16, f) != 16) throw std::runtime_error("WAV format chunk is damaged");
            format_ok = get16(fmt) == WAVE_FORMAT_PCM && get16(fmt + 2) == 1 && get32(fmt + 4) == conversation_rate && get16(fmt + 14) == 16;
            if (_fseeki64(f, static_cast<long long>(size - 16 + (size & 1)), SEEK_CUR)) throw std::runtime_error("WAV file is damaged");
        } else if (!std::memcmp(chunk, "data", 4)) {
            if (!format_ok) throw std::runtime_error("Expected a 16 kHz mono 16-bit WAV");
            return _ftelli64(f);
        } else if (_fseeki64(f, static_cast<long long>(size + (size & 1)), SEEK_CUR)) throw std::runtime_error("WAV file is damaged");
    }
}
}

StreamFormat stream_format(const WAVEFORMATEX& format) {
    StreamFormat result;
    result.rate = format.nSamplesPerSec;
    result.channels = format.nChannels;
    if (!result.rate || !result.channels || !format.nBlockAlign || format.nBlockAlign % format.nChannels)
        throw std::runtime_error("Audio device reported an invalid format");
    result.container_bytes = format.nBlockAlign / format.nChannels;
    bool is_float = format.wFormatTag == WAVE_FORMAT_IEEE_FLOAT, is_pcm = format.wFormatTag == WAVE_FORMAT_PCM;
    if (format.wFormatTag == WAVE_FORMAT_EXTENSIBLE) {
        if (format.cbSize < sizeof(WAVEFORMATEXTENSIBLE) - sizeof(WAVEFORMATEX)) throw std::runtime_error("Audio device reported a truncated format");
        const auto& extended = reinterpret_cast<const WAVEFORMATEXTENSIBLE&>(format);
        is_float = IsEqualGUID(extended.SubFormat, float_subtype);
        is_pcm = IsEqualGUID(extended.SubFormat, pcm_subtype);
    }
    if (is_float && result.container_bytes == 4) result.type = SampleType::float32;
    else if (is_pcm && result.container_bytes == 2) result.type = SampleType::pcm16;
    else if (is_pcm && result.container_bytes == 3) result.type = SampleType::pcm24;
    // 24 valid bits in a 32-bit container are left-justified, so they read as 32-bit.
    else if (is_pcm && result.container_bytes == 4) result.type = SampleType::pcm32;
    else throw std::runtime_error("Unsupported audio device format: tag " + std::to_string(format.wFormatTag) + ", " +
                                  std::to_string(format.wBitsPerSample) + " bits");
    return result;
}

void to_mono(const void* data, std::size_t frames, const StreamFormat& format, std::vector<float>& out) {
    const auto* bytes = static_cast<const unsigned char*>(data);
    const std::size_t channels = format.channels, width = format.container_bytes;
    out.reserve(out.size() + frames);
    for (std::size_t frame = 0; frame < frames; ++frame) {
        double sum = 0;
        for (std::size_t c = 0; c < channels; ++c) {
            const unsigned char* at = bytes + (frame * channels + c) * width;
            double value = 0;
            switch (format.type) {
            case SampleType::float32: { float f; std::memcpy(&f, at, 4); value = std::isfinite(f) ? f : 0.f; break; }
            case SampleType::pcm16: { std::int16_t v; std::memcpy(&v, at, 2); value = v / 32768.0; break; }
            case SampleType::pcm24: { std::int32_t v = at[0] | (at[1] << 8) | (at[2] << 16); if (v & 0x800000) v -= 0x1000000; value = v / 8388608.0; break; }
            case SampleType::pcm32: { std::int32_t v; std::memcpy(&v, at, 4); value = v / 2147483648.0; break; }
            }
            sum += value;
        }
        out.push_back(static_cast<float>(std::clamp(sum / channels, -1.0, 1.0)));
    }
}

Resampler::Resampler(unsigned from, unsigned to) : from_(from), to_(to) {
    if (!from || !to) throw std::runtime_error("Invalid sample rate");
    const unsigned g = std::gcd(from, to);
    up_ = to / g;
    down_ = from / g;
    // Cut-off a little below the lower Nyquist frequency, in cycles per input sample, and
    // 16 zero crossings of the sinc on each side.
    const double cutoff = .5 * std::min(1.0, double(to) / from) * .92;
    half_ = static_cast<std::size_t>(std::ceil(16 / (2 * cutoff)));
    const std::size_t width = 2 * half_ + 1;
    taps_.resize(std::size_t(up_) * width);
    for (unsigned phase = 0; phase < up_; ++phase) {
        double sum = 0;
        float* row = taps_.data() + std::size_t(phase) * width;
        for (std::size_t j = 0; j < width; ++j) {
            const double d = double(j) - double(half_) - double(phase) / up_;
            const double x = 2 * cutoff * d;
            const double sinc = std::abs(x) < 1e-12 ? 1 : std::sin(pi * x) / (pi * x);
            const double w = std::abs(d) / (half_ + 1);
            const double window = w >= 1 ? 0 : .42 + .5 * std::cos(pi * w) + .08 * std::cos(2 * pi * w);
            row[j] = static_cast<float>(sinc * window);
            sum += row[j];
        }
        for (std::size_t j = 0; j < width; ++j) row[j] = static_cast<float>(row[j] / sum);
    }
    // The stream starts with half_ zeros, so the first output needs no input from before it.
    history_.assign(half_, 0.f);
}

void Resampler::process(const float* input, std::size_t count, std::vector<float>& out) {
    history_.insert(history_.end(), input, input + count);
    const std::size_t width = 2 * half_ + 1;
    for (;;) {
        const unsigned long long position = next_ * down_;
        const unsigned long long first = position / up_; // Padded index of the first tap.
        if (first + width > base_ + history_.size()) break;
        const float* x = history_.data() + (first - base_);
        const float* h = taps_.data() + std::size_t(position % up_) * width;
        double sum = 0;
        for (std::size_t j = 0; j < width; ++j) sum += double(x[j]) * h[j];
        out.push_back(static_cast<float>(sum));
        ++next_;
    }
    const unsigned long long keep = (next_ * down_) / up_;
    if (keep > base_) {
        const auto drop = static_cast<std::size_t>(std::min<unsigned long long>(keep - base_, history_.size()));
        history_.erase(history_.begin(), history_.begin() + drop);
        base_ += drop;
    }
}

void Resampler::flush(std::vector<float>& out) {
    std::vector<float> zeros(half_, 0.f);
    process(zeros.data(), zeros.size(), out);
}

StreamAligner::StreamAligner(double tolerance_seconds, double idle_seconds) : tolerance_(tolerance_seconds), idle_(idle_seconds) {}

StreamAligner::Plan StreamAligner::packet(std::size_t count, double at) {
    Plan plan;
    const double rate = conversation_rate;
    if (std::isfinite(at)) {
        const long long expected = std::llround(at * rate), have = static_cast<long long>(frames_);
        const long long tolerance = std::llround(tolerance_ * rate), difference = expected - have;
        // After idle filling the silence was made up here, so the first real packet goes
        // exactly where its timestamp says rather than anywhere within the tolerance.
        if (difference > (filled_ ? 0 : tolerance)) plan.silence = static_cast<std::size_t>(difference);
        else if (difference < -tolerance) plan.drop = static_cast<std::size_t>(std::min<long long>(count, -difference));
        last_end_ = std::max(last_end_, at + count / rate);
    }
    filled_ = false;
    frames_ += plan.silence + count - plan.drop;
    if (!std::isfinite(at)) last_end_ = std::max(last_end_, frames_ / rate);
    return plan;
}

std::size_t StreamAligner::idle(double now, double lag) {
    if (!std::isfinite(now) || now - last_end_ < idle_) return 0;
    const long long target = std::llround((now - lag) * conversation_rate);
    if (target <= static_cast<long long>(frames_)) return 0;
    const auto silence = static_cast<std::size_t>(target - static_cast<long long>(frames_));
    frames_ += silence;
    filled_ = true;
    return silence;
}

std::size_t StreamAligner::finish(double now) {
    const long long target = std::llround(now * conversation_rate);
    if (!std::isfinite(now) || target <= static_cast<long long>(frames_)) return 0;
    const auto silence = static_cast<std::size_t>(target - static_cast<long long>(frames_));
    frames_ += silence;
    last_end_ = std::max(last_end_, now);
    return silence;
}

float mix_sample(float a, float b) {
    const double sum = double(a) + b, level = std::abs(sum);
    if (level <= .8) return static_cast<float>(sum);
    return static_cast<float>(std::copysign(.8 + .2 * std::tanh((level - .8) / .2), sum));
}

void ConversationMix::push(int source, const float* samples, std::size_t count) {
    sources_[source].insert(sources_[source].end(), samples, samples + count);
}

void ConversationMix::silence(int source, std::size_t count) {
    sources_[source].resize(sources_[source].size() + count, 0.f);
}

std::vector<float> ConversationMix::take(bool final) {
    auto& a = sources_[0];
    auto& b = sources_[1];
    const std::size_t count = final ? std::max(a.size(), b.size()) : std::min(a.size(), b.size());
    std::vector<float> out(count);
    for (std::size_t i = 0; i < count; ++i) out[i] = mix_sample(i < a.size() ? a[i] : 0.f, i < b.size() ? b[i] : 0.f);
    a.erase(a.begin(), a.begin() + std::min(count, a.size()));
    b.erase(b.begin(), b.begin() + std::min(count, b.size()));
    return out;
}

void normalize_peak(std::vector<float>& samples, double peak, double max_gain) {
    float highest = 0;
    for (float value : samples) highest = std::max(highest, std::abs(value));
    if (highest <= 1e-5f || highest >= peak) return;
    const double gain = std::min(peak / highest, max_gain);
    for (float& value : samples) value = static_cast<float>(std::clamp(value * gain, -1.0, 1.0));
}

std::size_t quiet_cut(const float* samples, std::size_t count, std::size_t from, std::size_t to) {
    constexpr std::size_t window = conversation_rate / 2, step = conversation_rate / 100;
    to = std::min(to, count);
    from = std::min(from, to);
    if (to - from < window) return to;
    std::vector<double> energy(to - from + 1, 0.0);
    for (std::size_t i = from; i < to; ++i) energy[i - from + 1] = energy[i - from] + double(samples[i]) * samples[i];
    std::size_t best = from;
    double lowest = INFINITY;
    for (std::size_t start = from; start + window <= to; start += step) {
        const double e = energy[start + window - from] - energy[start - from];
        if (e < lowest) { lowest = e; best = start; }
    }
    return best + window / 2;
}

WavWriter::~WavWriter() { try { close(); } catch (...) {} }

void WavWriter::open(const fs::path& path) {
    close();
    if (_wfopen_s(&file_, path.c_str(), L"wb") || !file_) { file_ = nullptr; throw std::runtime_error("Cannot create " + utf8(path.wstring())); }
    samples_ = 0;
    unsigned char header[44]{};
    std::memcpy(header, "RIFF", 4);
    std::memcpy(header + 8, "WAVEfmt ", 8);
    put32(header + 16, 16);
    put16(header + 20, WAVE_FORMAT_PCM);
    put16(header + 22, 1);
    put32(header + 24, conversation_rate);
    put32(header + 28, conversation_rate * 2);
    put16(header + 32, 2);
    put16(header + 34, 16);
    std::memcpy(header + 36, "data", 4);
    if (std::fwrite(header, 1, 44, file_) != 44) throw std::runtime_error("Cannot write the recording");
    update_header();
}

void WavWriter::write(const float* samples, std::size_t count) {
    if (!file_) throw std::runtime_error("The recording file is not open");
    std::vector<std::int16_t> pcm(count);
    for (std::size_t i = 0; i < count; ++i) {
        const float value = std::isfinite(samples[i]) ? std::clamp(samples[i], -1.f, 1.f) : 0.f;
        pcm[i] = static_cast<std::int16_t>(std::lround(value * 32767.f));
    }
    if (std::fwrite(pcm.data(), sizeof(std::int16_t), count, file_) != count) throw std::runtime_error("Cannot write the recording; is the disk full?");
    samples_ += count;
}

void WavWriter::update_header() {
    if (!file_) return;
    const unsigned long long bytes = std::min<unsigned long long>(samples_ * 2, 0xffffffffull - 36);
    unsigned char size[4];
    put32(size, static_cast<unsigned long>(36 + bytes));
    bool ok = !_fseeki64(file_, 4, SEEK_SET) && std::fwrite(size, 1, 4, file_) == 4;
    put32(size, static_cast<unsigned long>(bytes));
    ok = ok && !_fseeki64(file_, 40, SEEK_SET) && std::fwrite(size, 1, 4, file_) == 4;
    ok = ok && !_fseeki64(file_, 0, SEEK_END) && !std::fflush(file_);
    if (!ok) throw std::runtime_error("Cannot write the recording; is the disk full?");
}

void WavWriter::close() {
    if (!file_) return;
    std::FILE* file = file_;
    struct Closer { std::FILE*& f; std::FILE* handle; ~Closer() { std::fclose(handle); f = nullptr; } } closer{file_, file};
    update_header();
}

unsigned long long wav_samples(const fs::path& path) {
    File file(path);
    if (!file.f) throw std::runtime_error("Cannot open " + utf8(path.wstring()));
    const long long offset = wav_data_offset(file.f);
    // The samples run to the end of the file. The header can lag behind them in a file a
    // crash left behind, so the file's size is what counts.
    if (_fseeki64(file.f, 0, SEEK_END)) throw std::runtime_error("WAV file is damaged");
    const long long end = _ftelli64(file.f);
    return end > offset ? static_cast<unsigned long long>(end - offset) / 2 : 0;
}

std::vector<float> read_wav(const fs::path& path, unsigned long long offset, std::size_t count) {
    File file(path);
    if (!file.f) throw std::runtime_error("Cannot open " + utf8(path.wstring()));
    const long long data = wav_data_offset(file.f);
    if (_fseeki64(file.f, data + static_cast<long long>(offset * 2), SEEK_SET)) throw std::runtime_error("WAV file is damaged");
    std::vector<std::int16_t> pcm(count);
    pcm.resize(std::fread(pcm.data(), sizeof(std::int16_t), count, file.f));
    std::vector<float> result(pcm.size());
    for (std::size_t i = 0; i < pcm.size(); ++i) result[i] = pcm[i] / 32768.f;
    return result;
}

std::string conversation_name(std::time_t when) {
    std::tm local{};
    localtime_s(&local, &when);
    char text[32];
    std::strftime(text, sizeof(text), "%Y-%m-%d_%H-%M-%S", &local);
    return text;
}

std::string elapsed_label(double seconds) {
    const long long total = std::isfinite(seconds) && seconds > 0 ? static_cast<long long>(seconds) : 0;
    char text[32];
    if (total >= 3600) std::snprintf(text, sizeof(text), "%lld:%02lld:%02lld", total / 3600, total / 60 % 60, total % 60);
    else std::snprintf(text, sizeof(text), "%lld:%02lld", total / 60, total % 60);
    return text;
}
}
