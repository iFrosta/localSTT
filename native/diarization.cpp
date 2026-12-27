#include "diarization.hpp"
#include <sherpa-onnx/c-api.h>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <limits>
#include <mutex>
#include <numeric>
#include <stdexcept>
#include <thread>

namespace localstt {
namespace {
void normalize(std::vector<float>& v) {
    double sum = 0;
    for (float x : v) sum += double(x) * x;
    if (sum <= 0) { v.clear(); return; }
    const double scale = 1 / std::sqrt(sum);
    for (auto& x : v) x = static_cast<float>(x * scale);
}
double overlap(double a0, double a1, double b0, double b1) { return std::max(0.0, std::min(a1, b1) - std::max(a0, b0)); }
// CPU time of the whole process, all threads: the diarizer runs on a pool of its own.
double process_cpu_seconds() {
    FILETIME created, exited, kernel, user;
    if (!GetProcessTimes(GetCurrentProcess(), &created, &exited, &kernel, &user)) return 0;
    auto value = [](const FILETIME& t) { return (static_cast<unsigned long long>(t.dwHighDateTime) << 32 | t.dwLowDateTime) / 1e7; };
    return value(kernel) + value(user);
}
}

double cosine_similarity(const std::vector<float>& a, const std::vector<float>& b) {
    if (a.empty() || a.size() != b.size()) return 0;
    double dot = 0, na = 0, nb = 0;
    for (size_t i = 0; i < a.size(); ++i) { dot += double(a[i]) * b[i]; na += double(a[i]) * a[i]; nb += double(b[i]) * b[i]; }
    return na > 0 && nb > 0 ? dot / std::sqrt(na * nb) : 0;
}

std::map<int, int> settle_speakers(std::vector<VoiceCluster> clusters, bool fixed, const DiarizationTuning& tuning) {
    // Every diarizer id points at the cluster that absorbed it.
    std::map<int, int> owner;
    for (auto& c : clusters) { owner[c.id] = c.id; normalize(c.centroid); }
    auto absorb = [&](size_t into, size_t from) {
        auto& a = clusters[into];
        auto& b = clusters[from];
        if (!a.centroid.empty() && !b.centroid.empty()) {
            // Weighted by speech, so a long cluster's voice is not pulled about by a short one.
            for (size_t i = 0; i < a.centroid.size(); ++i) a.centroid[i] = static_cast<float>(a.centroid[i] * a.seconds + b.centroid[i] * b.seconds);
            normalize(a.centroid);
        } else if (a.centroid.empty()) a.centroid = b.centroid;
        a.seconds += b.seconds;
        a.first = std::min(a.first, b.first);
        for (auto& [id, target] : owner) if (target == b.id) target = a.id;
        clusters.erase(clusters.begin() + static_cast<std::ptrdiff_t>(from));
    };
    if (!fixed) {
        // Most alike first, while any pair is alike enough to be one person.
        for (;;) {
            double best = tuning.merge_similarity;
            size_t bi = 0, bj = 0;
            bool found = false;
            for (size_t i = 0; i < clusters.size(); ++i)
                for (size_t j = i + 1; j < clusters.size(); ++j) {
                    const double s = cosine_similarity(clusters[i].centroid, clusters[j].centroid);
                    if (s >= best) { best = s; bi = i; bj = j; found = true; }
                }
            if (!found) break;
            if (clusters[bj].seconds > clusters[bi].seconds) std::swap(bi, bj);
            absorb(bi, bj);
        }
        // Then the smallest cluster, while it is too small to trust, goes to the one it sounds
        // most like (with no voice to compare, to the largest).
        while (clusters.size() > 1) {
            const double total = std::accumulate(clusters.begin(), clusters.end(), 0.0, [](double s, const VoiceCluster& c) { return s + c.seconds; });
            size_t small = 0;
            for (size_t i = 1; i < clusters.size(); ++i) if (clusters[i].seconds < clusters[small].seconds) small = i;
            const bool trusted = clusters[small].seconds >= tuning.min_seconds && clusters[small].seconds >= tuning.min_share * total && !clusters[small].centroid.empty();
            if (trusted) break;
            size_t into = small == 0 ? 1 : 0;
            double best = -2;
            for (size_t i = 0; i < clusters.size(); ++i) {
                if (i == small) continue;
                const double s = clusters[small].centroid.empty() || clusters[i].centroid.empty() ? -1 : cosine_similarity(clusters[small].centroid, clusters[i].centroid);
                if (s > best || (s == best && clusters[i].seconds > clusters[into].seconds)) { best = s; into = i; }
            }
            absorb(into, small);
        }
    }
    std::sort(clusters.begin(), clusters.end(), [](const VoiceCluster& a, const VoiceCluster& b) { return a.first < b.first; });
    std::map<int, int> number;
    for (size_t i = 0; i < clusters.size(); ++i) number[clusters[i].id] = static_cast<int>(i);
    std::map<int, int> out;
    for (auto& [id, target] : owner) out[id] = number.at(target);
    return out;
}

std::vector<SpeakerTurn> relabel(const std::vector<SpeakerTurn>& turns, const std::map<int, int>& speakers) {
    std::vector<SpeakerTurn> out;
    for (auto t : turns) {
        const auto found = speakers.find(t.speaker);
        t.speaker = found == speakers.end() ? 0 : found->second;
        if (!out.empty() && out.back().speaker == t.speaker && t.start - out.back().end < .05) out.back().end = std::max(out.back().end, t.end);
        else out.push_back(t);
    }
    return out;
}

void assign_speakers(std::vector<Segment>& segments, const std::vector<SpeakerTurn>& turns, int first) {
    for (auto& s : segments) {
        if (turns.empty()) { s.speaker = first; continue; }
        std::map<int, double> covered;
        for (const auto& t : turns) if (const double o = overlap(s.start, s.end, t.start, t.end); o > 0) covered[t.speaker] += o;
        int speaker = -1;
        double most = 0;
        for (auto [k, v] : covered) if (v > most) { most = v; speaker = k; }
        if (speaker < 0) {
            double nearest = std::numeric_limits<double>::infinity();
            for (const auto& t : turns) {
                const double d = std::max(t.start - s.end, s.start - t.end);
                if (d < nearest) { nearest = d; speaker = t.speaker; }
            }
        }
        s.speaker = first + speaker;
    }
}

double SpeechMap::joined_length() const { return pieces.empty() ? 0 : pieces.back().joined + pieces.back().length; }

std::vector<SpeakerTurn> SpeechMap::to_source(const std::vector<SpeakerTurn>& joined) const {
    std::vector<SpeakerTurn> out;
    for (const auto& t : joined)
        for (const auto& p : pieces) {
            const double from = std::max(t.start, p.joined), to = std::min(t.end, p.joined + p.length);
            if (to > from) out.push_back({p.source + from - p.joined, p.source + to - p.joined, t.speaker});
        }
    std::sort(out.begin(), out.end(), [](const SpeakerTurn& a, const SpeakerTurn& b) { return a.start < b.start; });
    return out;
}

double SpeechMap::to_joined(double source) const {
    double best = 0, distance = std::numeric_limits<double>::infinity();
    for (const auto& p : pieces) {
        const double clamped = std::clamp(source, p.source, p.source + p.length);
        if (const double d = std::abs(source - clamped); d < distance) { distance = d; best = p.joined + clamped - p.source; }
    }
    return best;
}

SpeechMap speech_regions(const std::vector<Segment>& segments, double total, double pad, double gap) {
    std::vector<std::pair<double, double>> spans;
    for (const auto& s : segments) spans.push_back({std::max(0.0, s.start - pad), std::min(total, s.end + pad)});
    std::sort(spans.begin(), spans.end());
    std::vector<std::pair<double, double>> joined;
    for (auto [a, b] : spans) {
        if (b <= a) continue;
        if (!joined.empty() && a <= joined.back().second) joined.back().second = std::max(joined.back().second, b);
        else joined.push_back({a, b});
    }
    SpeechMap map;
    double at = 0;
    for (auto [a, b] : joined) {
        map.pieces.push_back({a, at, b - a});
        at += b - a + gap;
    }
    return map;
}

std::vector<std::wstring> speaker_labels(const std::wstring& me, const std::wstring& other, int remote) {
    std::vector<std::wstring> labels = {me};
    if (remote <= 1) labels.push_back(other);
    else for (int i = 1; i <= remote; ++i) labels.push_back(other + L" " + std::to_wstring(i));
    return labels;
}

int closer_voice(const std::vector<float>& sound, const std::vector<std::vector<float>>& voices, int current, double margin, double floor) {
    if (current < 0 || current >= static_cast<int>(voices.size())) return current;
    const double own = cosine_similarity(sound, voices[static_cast<size_t>(current)]);
    int best = current;
    double top = own;
    for (size_t i = 0; i < voices.size(); ++i)
        if (const double s = cosine_similarity(sound, voices[i]); s > top) { top = s; best = static_cast<int>(i); }
    return best != current && top >= floor && top - own >= margin ? best : current;
}

int remote_speakers_setting(const std::string& value) {
    if (value.size() == 1 && value[0] >= '1' && value[0] <= '4') return value[0] - '0';
    return 0;
}

namespace {
// The C API, resolved by name from sherpa-onnx-c-api.dll in the application folder. Nothing
// links to it, so LocalSTT starts without it.
struct Sherpa {
    HMODULE dll = nullptr;
    decltype(&SherpaOnnxCreateOfflineSpeakerDiarization) create = nullptr;
    decltype(&SherpaOnnxDestroyOfflineSpeakerDiarization) destroy = nullptr;
    decltype(&SherpaOnnxOfflineSpeakerDiarizationGetSampleRate) rate = nullptr;
    decltype(&SherpaOnnxOfflineSpeakerDiarizationProcess) process = nullptr;
    decltype(&SherpaOnnxOfflineSpeakerDiarizationResultGetNumSegments) count = nullptr;
    decltype(&SherpaOnnxOfflineSpeakerDiarizationResultSortByStartTime) sorted = nullptr;
    decltype(&SherpaOnnxOfflineSpeakerDiarizationDestroySegment) destroy_segments = nullptr;
    decltype(&SherpaOnnxOfflineSpeakerDiarizationDestroyResult) destroy_result = nullptr;
    decltype(&SherpaOnnxCreateSpeakerEmbeddingExtractor) create_extractor = nullptr;
    decltype(&SherpaOnnxDestroySpeakerEmbeddingExtractor) destroy_extractor = nullptr;
    decltype(&SherpaOnnxSpeakerEmbeddingExtractorDim) dimension = nullptr;
    decltype(&SherpaOnnxSpeakerEmbeddingExtractorCreateStream) create_stream = nullptr;
    decltype(&SherpaOnnxOnlineStreamAcceptWaveform) accept = nullptr;
    decltype(&SherpaOnnxOnlineStreamInputFinished) finished = nullptr;
    decltype(&SherpaOnnxSpeakerEmbeddingExtractorIsReady) ready = nullptr;
    decltype(&SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding) compute = nullptr;
    decltype(&SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding) destroy_embedding = nullptr;
    decltype(&SherpaOnnxDestroyOnlineStream) destroy_stream = nullptr;
};
template <class T> void resolve(HMODULE dll, T& fn, const char* name) {
    fn = reinterpret_cast<T>(GetProcAddress(dll, name));
    if (!fn) throw std::runtime_error(std::string("sherpa-onnx-c-api.dll has no ") + name);
}
const Sherpa& sherpa(const std::filesystem::path& root) {
    static std::mutex mutex;
    static Sherpa api;
    std::lock_guard lock(mutex);
    if (api.dll) return api;
    const auto path = root / L"sherpa-onnx-c-api.dll";
    if (!std::filesystem::exists(path)) throw std::runtime_error("speaker diarization is not installed (no sherpa-onnx-c-api.dll)");
    // Its onnxruntime.dll is the one beside it, not one Windows may have elsewhere.
    HMODULE dll = LoadLibraryExW(path.c_str(), nullptr, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
    if (!dll) throw std::runtime_error("cannot load sherpa-onnx-c-api.dll; Win32 error " + std::to_string(GetLastError()));
    Sherpa s;
    s.dll = dll;
    try {
        resolve(dll, s.create, "SherpaOnnxCreateOfflineSpeakerDiarization");
        resolve(dll, s.destroy, "SherpaOnnxDestroyOfflineSpeakerDiarization");
        resolve(dll, s.rate, "SherpaOnnxOfflineSpeakerDiarizationGetSampleRate");
        resolve(dll, s.process, "SherpaOnnxOfflineSpeakerDiarizationProcess");
        resolve(dll, s.count, "SherpaOnnxOfflineSpeakerDiarizationResultGetNumSegments");
        resolve(dll, s.sorted, "SherpaOnnxOfflineSpeakerDiarizationResultSortByStartTime");
        resolve(dll, s.destroy_segments, "SherpaOnnxOfflineSpeakerDiarizationDestroySegment");
        resolve(dll, s.destroy_result, "SherpaOnnxOfflineSpeakerDiarizationDestroyResult");
        resolve(dll, s.create_extractor, "SherpaOnnxCreateSpeakerEmbeddingExtractor");
        resolve(dll, s.destroy_extractor, "SherpaOnnxDestroySpeakerEmbeddingExtractor");
        resolve(dll, s.dimension, "SherpaOnnxSpeakerEmbeddingExtractorDim");
        resolve(dll, s.create_stream, "SherpaOnnxSpeakerEmbeddingExtractorCreateStream");
        resolve(dll, s.accept, "SherpaOnnxOnlineStreamAcceptWaveform");
        resolve(dll, s.finished, "SherpaOnnxOnlineStreamInputFinished");
        resolve(dll, s.ready, "SherpaOnnxSpeakerEmbeddingExtractorIsReady");
        resolve(dll, s.compute, "SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding");
        resolve(dll, s.destroy_embedding, "SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding");
        resolve(dll, s.destroy_stream, "SherpaOnnxDestroyOnlineStream");
    } catch (...) { FreeLibrary(dll); throw; }
    api = s;
    return api;
}

constexpr const wchar_t* segmentation_model = L"pyannote-segmentation-3.0.onnx";
constexpr const wchar_t* embedding_model = L"3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx";
// The diarizer's own clustering: a distance, larger merges more. Two similar male voices
// still come apart at this value; anything it splits too finely is merged afterwards.
constexpr float clustering_threshold = .7f;

// sherpa-onnx opens model files with narrow paths, in the system code page.
std::string model_path(const std::filesystem::path& root, const wchar_t* name) {
    const auto path = root / L"models" / L"diarization" / name;
    if (!std::filesystem::exists(path)) throw std::runtime_error("speaker diarization model missing: " + utf8(path.wstring()));
    const int n = WideCharToMultiByte(CP_ACP, WC_NO_BEST_FIT_CHARS, path.c_str(), -1, nullptr, 0, nullptr, nullptr);
    std::string out(n > 0 ? n - 1 : 0, '\0');
    BOOL lossy = FALSE;
    if (n > 0) WideCharToMultiByte(CP_ACP, WC_NO_BEST_FIT_CHARS, path.c_str(), -1, out.data(), n, nullptr, &lossy);
    if (n <= 0 || lossy) throw std::runtime_error("the application folder's path cannot be passed to the diarizer: " + utf8(path.wstring()));
    return out;
}
}

Diarization diarize(const std::vector<float>& audio, int remote, const std::filesystem::path& root, const std::vector<std::pair<double, double>>& sentences, const std::atomic<bool>* cancel) {
    const auto began = std::chrono::steady_clock::now();
    const double cpu_began = process_cpu_seconds();
    Diarization out;
    if (audio.empty()) return out;
    const auto& api = sherpa(root);
    const auto segmentation = model_path(root, segmentation_model), embedding = model_path(root, embedding_model);
    const int threads = static_cast<int>(std::clamp(std::thread::hardware_concurrency() / 2, 1u, 4u));
    SherpaOnnxOfflineSpeakerDiarizationConfig config{};
    config.segmentation.pyannote.model = segmentation.c_str();
    config.segmentation.num_threads = threads;
    config.segmentation.provider = "cpu";
    config.embedding.model = embedding.c_str();
    config.embedding.num_threads = threads;
    config.embedding.provider = "cpu";
    config.clustering.num_clusters = remote > 0 ? remote : 0;
    config.clustering.threshold = clustering_threshold;
    config.min_duration_on = .3f;
    config.min_duration_off = .5f;
    const auto* sd = api.create(&config);
    if (!sd) throw std::runtime_error("the diarizer could not load its models");
    struct Free { const Sherpa& a; const SherpaOnnxOfflineSpeakerDiarization* p; ~Free() { a.destroy(p); } } free_sd{api, sd};
    if (api.rate(sd) != static_cast<int32_t>(conversation_rate)) throw std::runtime_error("the diarizer expects " + std::to_string(api.rate(sd)) + " Hz");
    if (audio.size() > static_cast<size_t>(std::numeric_limits<int32_t>::max())) throw std::runtime_error("too much speech to diarize");
    const auto* result = api.process(sd, audio.data(), static_cast<int32_t>(audio.size()));
    if (!result) throw std::runtime_error("diarization failed");
    std::vector<SpeakerTurn> turns;
    {
        const int n = api.count(result);
        const auto* segments = api.sorted(result);
        for (int i = 0; i < n && segments; ++i) turns.push_back({segments[i].start, segments[i].end, segments[i].speaker});
        if (segments) api.destroy_segments(segments);
        api.destroy_result(result);
    }
    if (cancel && *cancel) return out;
    if (turns.empty()) { out.seconds = std::chrono::duration<double>(std::chrono::steady_clock::now() - began).count(); out.cpu_seconds = process_cpu_seconds() - cpu_began; return out; }

    // Each cluster's voice: the mean embedding of its longer turns, up to a minute of them.
    std::map<int, VoiceCluster> clusters;
    for (const auto& t : turns) {
        auto& c = clusters[t.speaker];
        if (c.seconds == 0) { c.id = t.speaker; c.first = t.start; }
        c.seconds += t.end - t.start;
        c.first = std::min(c.first, t.start);
    }
    out.found = static_cast<int>(clusters.size());
    if (clusters.size() < 2) {
        out.turns = relabel(turns, {{clusters.begin()->first, 0}});
        out.seconds = std::chrono::duration<double>(std::chrono::steady_clock::now() - began).count(); out.cpu_seconds = process_cpu_seconds() - cpu_began;
        return out;
    }
    SherpaOnnxSpeakerEmbeddingExtractorConfig ec{};
    ec.model = embedding.c_str();
    ec.num_threads = threads;
    ec.provider = "cpu";
    const auto* extractor = api.create_extractor(&ec);
    if (!extractor) throw std::runtime_error("the voice model could not be loaded");
    struct FreeExtractor { const Sherpa& a; const SherpaOnnxSpeakerEmbeddingExtractor* p; ~FreeExtractor() { a.destroy_extractor(p); } } free_extractor{api, extractor};
    const auto dim = static_cast<size_t>(api.dimension(extractor));
    // A unit voice embedding of audio[start, start + length), or nothing when too short.
    auto embed = [&](double start, double length) {
        std::vector<float> e;
        const auto from = static_cast<size_t>(std::max(0.0, start) * conversation_rate), count = static_cast<size_t>(length * conversation_rate);
        if (from >= audio.size()) return e;
        const auto* stream = api.create_stream(extractor);
        if (!stream) return e;
        api.accept(stream, static_cast<int32_t>(conversation_rate), audio.data() + from, static_cast<int32_t>(std::min(count, audio.size() - from)));
        api.finished(stream);
        if (api.ready(extractor, stream))
            if (const float* v = api.compute(extractor, stream)) {
                e.assign(v, v + dim);
                api.destroy_embedding(v);
                normalize(e);
            }
        api.destroy_stream(stream);
        return e;
    };
    // Each cluster's voice: the mean embedding of its longer turns, up to a minute of them.
    for (auto& [id, cluster] : clusters) {
        std::vector<SpeakerTurn> own;
        for (const auto& t : turns) if (t.speaker == id && t.end - t.start >= 1.0) own.push_back(t);
        std::sort(own.begin(), own.end(), [](const SpeakerTurn& a, const SpeakerTurn& b) { return a.end - a.start > b.end - b.start; });
        std::vector<double> sum(dim, 0.0);
        double used = 0;
        for (const auto& t : own) {
            if (used >= 60 || (cancel && *cancel)) break;
            const double length = std::min(10.0, t.end - t.start);
            const auto e = embed(t.start, length);
            if (e.size() != dim) continue;
            for (size_t i = 0; i < dim; ++i) sum[i] += e[i] * length;
            used += length;
        }
        if (used > 0) {
            cluster.centroid.resize(dim);
            std::transform(sum.begin(), sum.end(), cluster.centroid.begin(), [](double x) { return static_cast<float>(x); });
            normalize(cluster.centroid);
        }
    }
    std::vector<VoiceCluster> list;
    for (auto& [id, c] : clusters) list.push_back(c);
    const auto speakers = settle_speakers(list, remote > 0);
    out.turns = relabel(turns, speakers);
    out.speakers = 0;
    for (auto [id, n] : speakers) out.speakers = std::max(out.speakers, n + 1);
    if (out.speakers > 1 && !sentences.empty()) {
        // The settled voices, then a vote for each sentence long enough to judge by its own
        // sound: the segmentation's turns can lag a change of speaker by a second or two.
        std::vector<std::vector<double>> sums(static_cast<size_t>(out.speakers), std::vector<double>(dim, 0.0));
        for (const auto& c : list)
            if (c.centroid.size() == dim)
                for (size_t i = 0; i < dim; ++i) sums[static_cast<size_t>(speakers.at(c.id))][i] += c.centroid[i] * c.seconds;
        std::vector<std::vector<float>> voices;
        for (const auto& v : sums) {
            std::vector<float> f(v.size());
            std::transform(v.begin(), v.end(), f.begin(), [](double x) { return static_cast<float>(x); });
            normalize(f);
            voices.push_back(std::move(f));
        }
        std::vector<Segment> current;
        for (auto [a, b] : sentences) current.push_back({0, a, b, L""});
        assign_speakers(current, out.turns, 0);
        out.votes.assign(sentences.size(), -1);
        for (size_t i = 0; i < sentences.size(); ++i) {
            if (cancel && *cancel) break;
            const double length = sentences[i].second - sentences[i].first;
            if (length < 1.5) continue;
            const auto e = embed(sentences[i].first, std::min(length, 10.0));
            if (e.size() == dim) out.votes[i] = closer_voice(e, voices, current[i].speaker);
        }
    }
    out.seconds = std::chrono::duration<double>(std::chrono::steady_clock::now() - began).count(); out.cpu_seconds = process_cpu_seconds() - cpu_began;
    return out;
}

}
