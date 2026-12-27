#include "conversation.hpp"
#include <cmath>
#include <cstring>
#include <fstream>
#include <iostream>
#include <stdexcept>

using namespace localstt;
namespace {
constexpr double pi = 3.141592653589793;
void check(bool value, const std::string& description) {
    if (!value) throw std::runtime_error(description);
}
bool close_to(double a, double b, double tolerance) { return std::abs(a - b) <= tolerance; }
std::vector<float> tone(double frequency, unsigned rate, double seconds, double amplitude = .5) {
    std::vector<float> out(static_cast<std::size_t>(rate * seconds));
    for (std::size_t i = 0; i < out.size(); ++i) out[i] = static_cast<float>(amplitude * std::sin(2 * pi * frequency * i / rate));
    return out;
}
double rms(const std::vector<float>& x, std::size_t from, std::size_t to) {
    double sum = 0;
    for (std::size_t i = from; i < to; ++i) sum += double(x[i]) * x[i];
    return to > from ? std::sqrt(sum / (to - from)) : 0;
}
std::vector<float> resample(unsigned from, unsigned to, const std::vector<float>& input) {
    Resampler r(from, to);
    std::vector<float> out;
    r.process(input.data(), input.size(), out);
    r.flush(out);
    return out;
}
WAVEFORMATEXTENSIBLE extensible(unsigned rate, unsigned channels, unsigned bits, unsigned valid, bool is_float) {
    WAVEFORMATEXTENSIBLE f{};
    f.Format.wFormatTag = WAVE_FORMAT_EXTENSIBLE;
    f.Format.nChannels = static_cast<WORD>(channels);
    f.Format.nSamplesPerSec = rate;
    f.Format.wBitsPerSample = static_cast<WORD>(bits);
    f.Format.nBlockAlign = static_cast<WORD>(channels * bits / 8);
    f.Format.nAvgBytesPerSec = rate * f.Format.nBlockAlign;
    f.Format.cbSize = sizeof(WAVEFORMATEXTENSIBLE) - sizeof(WAVEFORMATEX);
    f.Samples.wValidBitsPerSample = static_cast<WORD>(valid);
    f.SubFormat = is_float ? GUID{0x00000003, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}}
                           : GUID{0x00000001, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}};
    return f;
}

void formats() {
    auto f = extensible(48000, 2, 32, 32, true);
    auto format = stream_format(f.Format);
    check(format.rate == 48000 && format.channels == 2 && format.type == SampleType::float32, "Extensible float, the usual shared-mode mix format");
    f = extensible(44100, 6, 32, 24, false);
    format = stream_format(f.Format);
    check(format.type == SampleType::pcm32 && format.channels == 6, "24 valid bits in a 32-bit container read as 32-bit PCM");
    check(stream_format(extensible(48000, 2, 24, 24, false).Format).type == SampleType::pcm24, "Packed 24-bit PCM");
    WAVEFORMATEX plain{WAVE_FORMAT_PCM, 1, 16000, 32000, 2, 16, 0};
    check(stream_format(plain).type == SampleType::pcm16, "Plain 16-bit PCM");
    WAVEFORMATEX eight{WAVE_FORMAT_PCM, 1, 8000, 8000, 1, 8, 0};
    bool threw = false;
    try { stream_format(eight); } catch (const std::exception&) { threw = true; }
    check(threw, "8-bit audio is refused, not misread");
    f = extensible(48000, 2, 32, 32, true);
    f.Format.cbSize = 0;
    threw = false;
    try { stream_format(f.Format); } catch (const std::exception&) { threw = true; }
    check(threw, "A truncated extensible format is refused");

    // Stereo float: the channels are averaged; a NaN from a driver becomes silence.
    const float stereo[] = {1.f, 0.f, -.5f, -.5f, NAN, .25f};
    std::vector<float> mono;
    to_mono(stereo, 3, stream_format(extensible(48000, 2, 32, 32, true).Format), mono);
    check(mono.size() == 3 && close_to(mono[0], .5, 1e-6) && close_to(mono[1], -.5, 1e-6) && close_to(mono[2], .125, 1e-6), "Float stereo to mono");
    const std::int16_t pcm[] = {16384, -32768};
    mono.clear();
    to_mono(pcm, 2, stream_format(plain), mono);
    check(close_to(mono[0], .5, 1e-6) && close_to(mono[1], -1, 1e-6), "16-bit PCM scale");
    // Packed 24-bit little-endian: +0x400000 (half scale) and -0x400000.
    const unsigned char packed[] = {0x00, 0x00, 0x40, 0x00, 0x00, 0xc0};
    mono.clear();
    to_mono(packed, 1, stream_format(extensible(48000, 2, 24, 24, false).Format), mono);
    check(mono.size() == 1 && close_to(mono[0], 0, 1e-6), "Packed 24-bit: +half and -half average to zero");
    mono.clear();
    to_mono(packed, 2, stream_format(WAVEFORMATEX{WAVE_FORMAT_PCM, 1, 48000, 144000, 3, 24, 0}), mono);
    check(close_to(mono[0], .5, 1e-6) && close_to(mono[1], -.5, 1e-6), "Packed 24-bit sign extension");
    // 5.1 in 32-bit containers: six channels averaged.
    std::int32_t surround[6] = {0x40000000, 0x40000000, 0, 0, 0, 0};
    mono.clear();
    to_mono(surround, 1, stream_format(extensible(48000, 6, 32, 24, false).Format), mono);
    check(close_to(mono[0], 1.0 / 6, 1e-6), "Six channels averaged");
}

void resampling() {
    // 48 kHz to 16 kHz: a third as many samples, speech-band tones kept, tones above the new
    // Nyquist frequency removed rather than folded back into the speech band.
    auto low = resample(48000, 16000, tone(440, 48000, 1));
    check(close_to(double(low.size()), 16000, 64), "48 kHz to 16 kHz length");
    check(close_to(rms(low, 1000, 15000), .5 / std::sqrt(2), .01), "A 440 Hz tone keeps its level");
    auto high = resample(48000, 16000, tone(10000, 48000, 1));
    check(rms(high, 1000, 15000) < .005, "10 kHz does not alias into the 16 kHz stream");
    auto cd = resample(44100, 16000, tone(1000, 44100, 1));
    check(close_to(double(cd.size()), 16000, 64), "44.1 kHz to 16 kHz length");
    check(close_to(rms(cd, 1000, 15000), .5 / std::sqrt(2), .01), "A 1 kHz tone through 44.1 kHz keeps its level");
    // The tone's frequency survives: count zero crossings over one second.
    int crossings = 0;
    for (std::size_t i = 1001; i < 15000; ++i) crossings += (cd[i - 1] < 0) != (cd[i] < 0);
    check(close_to(crossings, 2 * 1000 * 14000.0 / 16000, 4), "Pitch is unchanged");
    auto up = resample(8000, 16000, tone(300, 8000, .5));
    check(close_to(double(up.size()), 8000, 64) && close_to(rms(up, 500, 7500), .5 / std::sqrt(2), .01), "8 kHz is upsampled");
    std::vector<float> dc(9600, .5f);
    auto flat = resample(96000, 16000, dc);
    check(close_to(flat[800], .5, 1e-3), "DC passes at unity gain");
    // Fed in uneven packets, as a device delivers it, the output is the same.
    const auto input = tone(523, 44100, .7);
    Resampler streaming(44100, 16000);
    std::vector<float> pieces;
    for (std::size_t at = 0, n = 1; at < input.size(); at += n, n = n * 7 % 997 + 1)
        streaming.process(input.data() + at, std::min(n, input.size() - at), pieces);
    streaming.flush(pieces);
    const auto whole = resample(44100, 16000, input);
    check(pieces.size() == whole.size(), "Packet sizes do not change the output length");
    double worst = 0;
    for (std::size_t i = 0; i < whole.size(); ++i) worst = std::max(worst, double(std::abs(whole[i] - pieces[i])));
    check(worst < 1e-6, "Packet sizes do not change the output");
}

void alignment() {
    const double rate = conversation_rate;
    StreamAligner a;
    auto plan = a.packet(160, 0.0);
    check(plan.silence == 0 && plan.drop == 0 && a.frames() == 160, "First packet on time");
    plan = a.packet(160, .01);
    check(plan.silence == 0 && plan.drop == 0, "Next packet on time");
    plan = a.packet(160, .03); // 10 ms early or late is jitter, not a gap.
    check(plan.silence == 0 && plan.drop == 0, "Jitter inside the tolerance is left alone");
    // Loopback while nothing played: the next packet comes stamped 1 s on.
    plan = a.packet(160, 1.0);
    check(plan.silence == static_cast<std::size_t>(rate * 1.0) - 480, "A gap before a packet becomes silence");
    check(a.frames() == static_cast<unsigned long long>(rate * 1.0 + 160), "After the gap the stream is on the clock");
    // A stream that runs ahead of its timestamps loses the excess.
    plan = a.packet(1600, .9);
    check(plan.drop == 1600 && plan.silence == 0, "Packets from before the stream's position are dropped");
    plan = a.packet(1600, 1.01);
    check(plan.drop == 0 && plan.silence == 0, "Back in line");
    plan = a.packet(160, NAN);
    check(plan.drop == 0 && plan.silence == 0 && a.frames() == 16000 + 160 + 1600 + 160, "A packet with no usable time is appended");

    // Nothing delivered: silence only after the idle threshold, up to now minus the lag.
    StreamAligner quiet;
    check(quiet.idle(.3) == 0, "Not idle yet");
    check(quiet.idle(.6) == static_cast<std::size_t>(rate * .55), "Idle: filled up to now - 50 ms");
    check(quiet.idle(.61) == 160, "Idle keeps filling as time passes");
    // The first packet after idle filling goes exactly where its timestamp says (filled to
    // 0.56 s, stamped 0.6 s: 40 ms more silence), not anywhere within the tolerance.
    plan = quiet.packet(160, .6);
    check(plan.silence == 640 && plan.drop == 0, "A packet after idle filling lands on its timestamp");
    plan = quiet.packet(160, .62);
    check(plan.silence == 0 && plan.drop == 0, "Then the tolerance applies again");
    check(quiet.idle(.8) == 0, "Packets arriving: no idle filling");
    const auto before = quiet.frames();
    check(quiet.finish(2.0) == static_cast<std::size_t>(rate * 2.0 - before) && quiet.frames() == static_cast<unsigned long long>(rate * 2.0), "Finish pads to the end time");
    StreamAligner early;
    plan = early.packet(3200, -.1);
    check(plan.drop == 1600, "Audio from before the recording began is dropped");
}

void mixing() {
    check(close_to(mix_sample(.3f, -.1f), .2, 1e-6) && mix_sample(0, 0) == 0, "Quiet sums pass unchanged");
    check(mix_sample(.9f, .9f) < 1 && mix_sample(.9f, .9f) > .9f && mix_sample(-.9f, -.9f) == -mix_sample(.9f, .9f), "Loud sums bend toward 1, symmetrically");
    check(mix_sample(1, 1) < 1.f && mix_sample(.6f, .6f) < mix_sample(.7f, .7f), "Never clips; still monotonic");
    ConversationTracks m;
    std::vector<float> mic(100, .1f), computer(60, .2f);
    m.push(0, mic.data(), mic.size());
    m.push(1, computer.data(), computer.size());
    auto out = m.take();
    check(out.size() == 120 && close_to(out[0], .1, 1e-6) && close_to(out[1], .2, 1e-6), "Only what both sources delivered, interleaved");
    check(m.pending(0) == 40 && m.pending(1) == 0, "The rest waits");
    m.silence(1, 10);
    out = m.take();
    check(out.size() == 20 && close_to(out[18], .1, 1e-6) && out[19] == 0, "Silence lets the other source through");
    out = m.take(true);
    check(out.size() == 60 && m.pending(0) == 0 && out[59] == 0, "At the end the shorter source is padded");
}

// The whole capture path without a device: a microphone at 44.1 kHz 16-bit mono delivering
// every 10 ms, and loopback at 48 kHz float stereo that delivers only while something plays,
// at 1.0-1.5 s and 3.0-3.2 s. The mix must have the computer's tone exactly there.
void pipeline() {
    struct Fake { StreamFormat format; Resampler resampler; StreamAligner aligner; };
    Fake mic{{44100, 1, 2, SampleType::pcm16}, Resampler(44100, 16000), StreamAligner()};
    Fake computer{{48000, 2, 4, SampleType::float32}, Resampler(48000, 16000), StreamAligner()};
    ConversationTracks mix;
    std::vector<float> stereo;
    auto feed = [&](int index, Fake& f, const void* data, std::size_t frames, double at) {
        std::vector<float> mono, out;
        to_mono(data, frames, f.format, mono);
        f.resampler.process(mono.data(), mono.size(), out);
        auto plan = f.aligner.packet(out.size(), at);
        mix.silence(index, plan.silence);
        if (plan.drop < out.size()) mix.push(index, out.data() + plan.drop, out.size() - plan.drop);
    };
    for (int tick = 0; tick < 400; ++tick) {
        const double at = tick * .01, now = at + .015;
        std::vector<std::int16_t> voice(441, 30); // A quiet, steady microphone.
        feed(0, mic, voice.data(), voice.size(), at);
        if ((at >= 1.0 && at < 1.5) || (at >= 3.0 && at < 3.2)) {
            std::vector<float> frames(480 * 2);
            for (int i = 0; i < 480; ++i) frames[2 * i] = frames[2 * i + 1] = static_cast<float>(.5 * std::sin(2 * pi * 1000 * (at + i / 48000.0)));
            feed(1, computer, frames.data(), 480, at);
        }
        for (auto* f : {&mic, &computer}) mix.silence(f == &mic ? 0 : 1, f->aligner.idle(now));
        auto out = mix.take();
        stereo.insert(stereo.end(), out.begin(), out.end());
    }
    mix.silence(0, mic.aligner.finish(4.0));
    mix.silence(1, computer.aligner.finish(4.0));
    auto out = mix.take(true);
    stereo.insert(stereo.end(), out.begin(), out.end());
    std::vector<float> recorded, voice;
    for (std::size_t i = 0; i + 1 < stereo.size(); i += 2) { voice.push_back(stereo[i]); recorded.push_back(stereo[i + 1]); }
    check(close_to(double(recorded.size()), 4.0 * 16000, 400), "Both tracks are as long as the recording");
    check(rms(voice, 0, voice.size()) < .01, "The computer's sound stays out of the microphone track");
    auto loud = [&](double from, double to) { return rms(recorded, static_cast<std::size_t>(from * 16000), static_cast<std::size_t>(to * 16000)); };
    check(loud(.2, .95) < .01 && loud(1.55, 2.95) < .01 && loud(3.25, 3.9) < .01, "Silence where the computer played nothing");
    check(loud(1.05, 1.45) > .3 && loud(3.05, 3.15) > .3, "The computer's sound where it played");
    // The onset of the second burst lands within 20 ms of 3.0 s although nothing was delivered
    // for 1.5 s before it.
    std::size_t onset = 0;
    for (std::size_t i = static_cast<std::size_t>(2.5 * 16000); i < recorded.size(); ++i) if (std::abs(recorded[i]) > .1) { onset = i; break; }
    check(close_to(onset / 16000.0, 3.0, .02), "The second burst is in place: " + std::to_string(onset / 16000.0));
}

void levels_and_cuts() {
    std::vector<float> quiet = {.01f, -.035f, .02f};
    normalize_peak(quiet, .35, 25);
    check(close_to(quiet[1], -.35, 1e-6) && close_to(quiet[0], .1, 1e-6), "Quiet audio is raised to the peak");
    std::vector<float> faint = {.001f};
    normalize_peak(faint, .35, 25);
    check(close_to(faint[0], .025, 1e-6), "By at most the maximum gain");
    std::vector<float> loud = {.8f, -.5f};
    normalize_peak(loud, .35, 25);
    check(loud[0] == .8f, "Loud audio is left alone");
    std::vector<float> silent(10, 0.f);
    normalize_peak(silent, .35, 25);
    check(silent[0] == 0, "Silence stays silence");

    // Speech-like noise everywhere except a pause at 7.2-8.0 s: the cut lands in the pause.
    std::vector<float> audio(10 * 16000);
    unsigned seed = 1;
    for (auto& v : audio) { seed = seed * 1103515245 + 12345; v = ((seed >> 16) % 2000) / 10000.f - .1f; }
    for (std::size_t i = static_cast<std::size_t>(7.2 * 16000); i < 8 * 16000; ++i) audio[i] *= .01f;
    const auto cut = quiet_cut(audio.data(), audio.size(), 5 * 16000, 10 * 16000);
    check(cut > 7.2 * 16000 && cut < 8 * 16000, "The cut falls in the pause");
    check(quiet_cut(audio.data(), audio.size(), 9 * 16000, 20 * 16000) <= audio.size(), "A range past the end is clamped");
    check(quiet_cut(audio.data(), 100, 0, 100) == 100, "Too short to search: the end");
}

void wav_files() {
    const auto root = fs::temp_directory_path() / (L"localstt-conversation-test-" + std::to_wstring(GetCurrentProcessId()));
    fs::create_directories(root);
    struct Cleanup { fs::path p; ~Cleanup() { std::error_code ec; fs::remove_all(p, ec); } } cleanup{root};
    const auto file = root / L"\u0440\u0430\u0437\u0433\u043e\u0432\u043e\u0440.wav";
    const auto signal = tone(440, 16000, 1.5, .5);
    {
        WavWriter w;
        w.open(file);
        w.write(signal.data(), 10000);
        w.update_header();
        w.write(signal.data() + 10000, signal.size() - 10000);
        w.close();
        check(w.frames() == signal.size(), "Samples counted");
    }
    check(fs::file_size(file) == 44 + signal.size() * 2, "Header and 16-bit samples");
    check(wav_shape(file).frames == signal.size() && wav_shape(file).channels == 1, "Sample count read back");
    auto part = read_wav(file, 8000, 4000);
    check(part.size() == 4000 && close_to(part[123], signal[8123], 1.0 / 32000), "A range reads back");
    check(read_wav(file, signal.size() - 10, 100).size() == 10, "Reading past the end returns what is there");
    // A file left by a crash: samples beyond what the header says still count.
    { std::ofstream extra(file, std::ios::binary | std::ios::app); const char zeros[200]{}; extra.write(zeros, sizeof(zeros)); }
    check(wav_shape(file).frames == signal.size() + 100, "Samples after a stale header are counted");
    // The generic decoder agrees that it is a valid WAV of that length.
    std::ifstream in(file, std::ios::binary);
    char riff[4];
    in.read(riff, 4);
    check(!std::memcmp(riff, "RIFF", 4), "RIFF header");
    bool threw = false;
    try { wav_shape(root / L"missing.wav"); } catch (const std::exception&) { threw = true; }
    check(threw, "A missing file is an error");

    // Stereo, as a conversation is recorded: left the microphone, right the computer.
    const auto two = root / L"stereo.wav";
    std::vector<float> interleaved;
    for (std::size_t i = 0; i < 1600; ++i) { interleaved.push_back(.25f); interleaved.push_back(i < 800 ? -.5f : 0.f); }
    { WavWriter w; w.open(two, 2); w.write(interleaved.data(), 1600); }
    check(fs::file_size(two) == 44 + 1600 * 4 && wav_shape(two).channels == 2 && wav_shape(two).frames == 1600, "Stereo frames");
    auto left = read_wav(two, 100, 10, 0), right = read_wav(two, 100, 10, 1), both = read_wav(two, 100, 10, -1);
    check(left.size() == 10 && close_to(left[0], .25, 1e-4) && close_to(right[0], -.5, 1e-4) && close_to(both[0], -.25, 1e-4), "Each channel and the downmix read back");
    check(close_to(read_wav(two, 900, 1, 1)[0], 0, 1e-6) && read_wav(two, 1590, 100, 0).size() == 10, "Ranges of a stereo file");
    // An old mono recording reads the same for either channel.
    check(close_to(read_wav(file, 8000, 1, 1)[0], read_wav(file, 8000, 1, -1)[0], 1e-9), "A mono file has one channel for all");
}

void dialogue() {
    // Words to segments: a sentence end, or a pause of 0.8 s, starts a new one.
    std::vector<Word> words = {{L" Привет,", .0, .4}, {L" как", .5, .7}, {L" дела?", .8, 1.1}, {L" Я", 1.5, 1.6}, {L" тут.", 1.7, 2.0},
                               {L" Потом", 3.5, 3.9}, {L" ещё", 4.0, 4.2}};
    auto segments = segments_from_words(words, 1, 60);
    check(segments.size() == 3, "Three segments: " + std::to_string(segments.size()));
    check(segments[0].text == L"Привет, как дела?" && close_to(segments[0].start, 60, 1e-9) && close_to(segments[0].end, 61.1, 1e-9) && segments[0].speaker == 1, "First segment, offset by the piece's start");
    check(segments[1].text == L"Я тут." && segments[2].text == L"Потом ещё" && close_to(segments[2].start, 63.5, 1e-9), "Split after a sentence and after a pause");
    std::vector<Word> run;
    for (int i = 0; i < 40; ++i) run.push_back({i % 5 == 4 ? L" слово," : L" слово", i * 1.0, i * 1.0 + .7});
    auto long_run = segments_from_words(run, 0, 0, .8, 10);
    check(long_run.size() >= 3 && long_run[0].end - long_run[0].start >= 10, "A long run splits at a comma once it is long");
    // The aligner's words touch; a sentence end still splits, a comma does not.
    auto touching = segments_from_words({{L" Да.", 0, .5}, {L" Нет,", .5, 1}, {L" конечно!", 1, 1.6}, {L" Ладно", 1.6, 2}}, 0, 0);
    check(touching.size() == 3 && touching[1].text == L"Нет, конечно!", "Touching words split at sentence ends only");
    // A word that swallowed the silence before it starts where its letters allow.
    auto swallowed = segments_from_words({{L" Как", 0, .3}, {L" дела", .3, .8}, {L" хорошо", .8, 9}}, 1, 0);
    check(swallowed.size() == 2 && swallowed[1].text == L"хорошо" && close_to(swallowed[1].start, 9 - (.25 + .12 * 6), 1e-9), "A word cannot span a silence: " + std::to_string(swallowed.size()));
    check(segments_from_words({}, 0, 0).empty() && segments_from_words({{L"  ", 0, 1}}, 0, 0).empty(), "No words, no segments");

    // Similarity: case, ё and punctuation ignored; near spellings match; each word counts once.
    check(close_to(text_similarity(L"Ну, ЕЩЁ раз.", L"ну еще раз"), 1, 1e-9), "Case, ё and punctuation do not matter");
    check(close_to(text_similarity(L"привет привет", L"привет"), .5, 1e-9), "A reference word is used once");
    check(text_similarity(L"конференция началась", L"конференцыя началась") == 1, "Small spelling differences match");
    check(text_similarity(L"кот", L"кит") == 0, "Short words must match exactly");
    check(text_similarity(L"", L"что-то") == 0 && word_count(L"  раз, два-три ") == 3, "Empty text; word count");

    // Echo: a microphone segment repeating the overlapping remote words is dropped; the user's
    // own words, or a repeat at another time, are kept.
    std::vector<Segment> theirs = {{1, 10, 14, L"Давайте обсудим план на следующую неделю"}, {1, 30, 31, L"Да"}};
    std::vector<Segment> mine = {{0, 10.2, 13.9, L"давайте обсудим план на следующую неделю"},   // echo
                                 {0, 15, 17, L"Хорошо, я согласен с этим планом"},                // own speech
                                 {0, 40, 43, L"давайте обсудим план на следующую неделю"},       // same words, later
                                 {0, 30.1, 30.8, L"Да"},                                         // short, ambiguous
                                 {0, 11, 13, L"план на неделю мне не нравится совсем"}};         // overlapping, own words
    std::size_t dropped = 0;
    auto kept = drop_echo(mine, theirs, {}, &dropped);
    check(dropped == 1 && kept.size() == 4 && kept[0].text.starts_with(L"Хорошо"), "Only the clear echo is dropped without levels");
    // With levels showing an echo (computer loud, microphone quieter), the short repeat goes
    // too; with the microphone louder than the speakers, it is the user's own "Да" and stays.
    auto echo_levels = [](double, double) { return std::pair{.02, .2}; };
    auto own_levels = [](double, double) { return std::pair{.3, .1}; };
    kept = drop_echo(mine, theirs, echo_levels, &dropped);
    check(dropped == 2, "A short repeat with echo levels is dropped: " + std::to_string(dropped));
    kept = drop_echo(mine, theirs, own_levels, &dropped);
    check(dropped == 1, "A short repeat louder in the microphone is kept");
    std::vector<Segment> partial = {{0, 10, 14, L"давайте обсудим план вообще другой"}}; // 3 of 5 words = 60 %
    check(drop_echo(partial, theirs, {}, &dropped).size() == 1 && drop_echo(partial, theirs, echo_levels, &dropped).empty(), "A partial repeat needs the levels to be dropped");

    // Merge: time order, one turn per run of one speaker.
    std::vector<Segment> a = {{0, 0, 2, L"Привет."}, {0, 2.5, 3, L"Как ты?"}, {0, 20, 21, L"Пока."}};
    std::vector<Segment> b = {{1, 4, 8, L"Нормально."}, {1, 9, 12, L"А ты?"}, {1, 3.0, 3.5, L""}};
    auto turns = merge_dialogue(a, b);
    check(turns.size() == 3 && turns[0].text == L"Привет. Как ты?" && turns[1].text == L"Нормально. А ты?" && turns[2].speaker == 0, "Turns in time order, same speaker joined");
    check(close_to(turns[1].start, 4, 1e-9) && close_to(turns[1].end, 12, 1e-9), "A turn spans its segments");
    std::vector<Segment> late = {{1, 5, 6, L"Второй"}}, early = {{0, 1, 2, L"Первый"}};
    turns = merge_dialogue(late, early);
    check(turns.size() == 2 && turns[0].text == L"Первый", "Ordered by time, not by track");

    // Both output formats.
    turns = merge_dialogue(a, b);
    const std::vector<std::wstring> labels = {L"Я", L"Собеседник"};
    check(format_dialogue(turns, labels, true) == L"[00:00] Я: Привет. Как ты?\r\n[00:04] Собеседник: Нормально. А ты?\r\n[00:20] Я: Пока.", "Saved file format");
    check(format_dialogue(turns, labels, false) == L"Я: Привет. Как ты?\r\nСобеседник: Нормально. А ты?\r\nЯ: Пока.", "Pasted format");
    check(format_dialogue({}, labels, true).empty(), "No turns, no text");
    check(clock_label(0) == "00:00" && clock_label(247.6) == "04:07" && clock_label(3723) == "1:02:03", "Clock labels");
}

void names() {
    const auto name = conversation_name(std::time(nullptr));
    check(name.size() == 19 && name[4] == '-' && name[7] == '-' && name[10] == '_' && name[13] == '-' && name[16] == '-', "YYYY-MM-DD_HH-MM-SS: " + name);
    check(elapsed_label(0) == "0:00" && elapsed_label(247.9) == "4:07" && elapsed_label(3723) == "1:02:03" && elapsed_label(10800) == "3:00:00", "Elapsed labels");
    check(elapsed_label(-1) == "0:00" && elapsed_label(NAN) == "0:00", "Nonsense times show zero");
}
}

int main() {
    try {
        formats();
        resampling();
        alignment();
        mixing();
        pipeline();
        dialogue();
        levels_and_cuts();
        wav_files();
        names();
        std::cout << "Conversation format conversion, resampling, alignment, mixing and WAV tests passed\n";
        return 0;
    } catch (const std::exception& error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
}
