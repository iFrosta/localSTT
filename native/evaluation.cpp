#include "evaluation.hpp"
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <fstream>
#include <mutex>

namespace localstt {
namespace {
std::mutex eval_mutex;
bool valid_id(std::string_view id) {
    return !id.empty() && id.size() < 64 && std::all_of(id.begin(), id.end(), [](char c) { return (c >= '0' && c <= '9') || c == '-'; });
}
fs::path file(const fs::path& dir, const std::string& id, std::wstring_view suffix) {
    if (!valid_id(id)) throw std::runtime_error("Invalid evaluation recording id");
    return dir / (wide(id) + std::wstring(suffix));
}
// Ids of the recordings in the folder, oldest first.
std::vector<std::string> ids(const fs::path& dir) {
    std::vector<std::string> out;
    std::error_code ec;
    for (auto it = fs::directory_iterator(dir, ec); !ec && it != fs::directory_iterator(); it.increment(ec)) {
        const auto name = it->path().filename().wstring();
        if (!name.ends_with(L".json")) continue;
        auto id = utf8(name.substr(0, name.size() - 5));
        if (valid_id(id)) out.push_back(std::move(id));
    }
    std::sort(out.begin(), out.end());
    return out;
}
void remove_recording(const fs::path& dir, const std::string& id) {
    std::error_code ec;
    for (auto suffix : {L".wav", L".ref.txt", L".json"}) fs::remove(file(dir, id, suffix), ec);
}
std::size_t prune(const fs::path& dir, int keep) {
    auto all = ids(dir);
    std::vector<std::string> unchecked;
    std::error_code ec;
    for (auto& id : all) if (!fs::exists(file(dir, id, L".ref.txt"), ec)) unchecked.push_back(id);
    const std::size_t limit = std::size_t(std::max(0, keep));
    if (unchecked.size() <= limit) return 0;
    const std::size_t excess = unchecked.size() - limit;
    for (std::size_t i = 0; i < excess; ++i) remove_recording(dir, unchecked[i]);
    return excess;
}
}

fs::path evaluation_dir(const fs::path& state_dir) { return state_dir / L"eval"; }

void write_wav(const fs::path& path, const std::vector<float>& samples, int rate) {
    auto put32 = [](std::ofstream& f, std::uint32_t v) { char b[4] = {char(v), char(v >> 8), char(v >> 16), char(v >> 24)}; f.write(b, 4); };
    auto put16 = [](std::ofstream& f, std::uint16_t v) { char b[2] = {char(v), char(v >> 8)}; f.write(b, 2); };
    const std::uint32_t bytes = std::uint32_t(std::min<std::size_t>(samples.size(), 0x7fff0000u / 2) * 2);
    auto partial = path;
    partial += L".partial";
    {
        std::ofstream f(partial, std::ios::binary | std::ios::trunc);
        f.write("RIFF", 4); put32(f, 36 + bytes); f.write("WAVEfmt ", 8); put32(f, 16);
        put16(f, 1); put16(f, 1); put32(f, std::uint32_t(rate)); put32(f, std::uint32_t(rate) * 2); put16(f, 2); put16(f, 16);
        f.write("data", 4); put32(f, bytes);
        std::vector<std::int16_t> pcm(bytes / 2);
        for (std::size_t i = 0; i < pcm.size(); ++i) pcm[i] = std::int16_t(std::lround(std::clamp(samples[i], -1.0f, 1.0f) * 32767.0f));
        f.write(reinterpret_cast<const char*>(pcm.data()), std::streamsize(bytes));
        if (!f) throw std::runtime_error("Cannot write " + utf8(path.wstring()));
    }
    fs::rename(partial, path);
}

std::string save_evaluation(const fs::path& dir, const std::vector<float>& audio, Json info, int keep) {
    std::lock_guard lock(eval_mutex);
    fs::create_directories(dir);
    SYSTEMTIME t;
    GetLocalTime(&t);
    char stamp[32];
    sprintf_s(stamp, "%04u%02u%02u-%02u%02u%02u-%03u", t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond, t.wMilliseconds);
    std::string id = stamp;
    std::error_code ec;
    for (int n = 1; fs::exists(file(dir, id, L".json"), ec); ++n) id = std::string(stamp) + "-" + std::to_string(n);
    write_wav(file(dir, id, L".wav"), audio);
    info["id"] = id;
    info["ts"] = timestamp();
    info["audio_seconds"] = double(audio.size()) / 16000;
    // The metadata last: a recording is listed only once its audio is complete.
    write_json(file(dir, id, L".json"), info);
    prune(dir, keep);
    return id;
}

std::vector<EvalRecording> list_evaluations(const fs::path& dir) {
    std::lock_guard lock(eval_mutex);
    std::vector<EvalRecording> out;
    auto all = ids(dir);
    for (auto it = all.rbegin(); it != all.rend(); ++it) {
        EvalRecording r{*it, Json::object(), std::nullopt, file(dir, *it, L".wav")};
        try { r.info = read_json(file(dir, *it, L".json")); } catch (const std::exception&) {}
        if (auto text = read_text(file(dir, *it, L".ref.txt"))) r.reference = wide(*text);
        out.push_back(std::move(r));
    }
    return out;
}

void set_evaluation_reference(const fs::path& dir, const std::string& id, std::wstring_view text) {
    std::lock_guard lock(eval_mutex);
    const auto path = file(dir, id, L".ref.txt");
    std::error_code ec;
    if (!fs::exists(file(dir, id, L".json"), ec)) throw std::runtime_error("This recording no longer exists");
    auto partial = path;
    partial += L".partial";
    {
        std::ofstream f(partial, std::ios::binary | std::ios::trunc);
        f << utf8(trim(std::wstring(text)));
        if (!f) throw std::runtime_error("Cannot save the correct text");
    }
    fs::rename(partial, path);
}

void delete_evaluation(const fs::path& dir, const std::string& id) {
    std::lock_guard lock(eval_mutex);
    remove_recording(dir, id);
}

std::size_t prune_evaluations(const fs::path& dir, int keep) {
    std::lock_guard lock(eval_mutex);
    return prune(dir, keep);
}
}
