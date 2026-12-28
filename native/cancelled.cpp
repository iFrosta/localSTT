#include "cancelled.hpp"
#include "conversation.hpp"
#include "evaluation.hpp"
#include <cmath>
#include <cstdio>
#include <fstream>

namespace localstt {

std::string recovery_mode(std::string_view mode) { return mode == "cleanup" ? "cleanup" : "dictation"; }

bool kept_expired(std::int64_t when, std::int64_t now) { return now - when >= kept_max_age_seconds; }

Json kept_sidecar(const KeptInfo& info) {
    return {{"kind", "localstt-cancelled-recording"}, {"version", 1}, {"mode", info.mode}, {"when", info.when}, {"seconds", info.seconds}};
}

std::optional<KeptInfo> parse_kept_sidecar(const Json& sidecar) {
    if (!sidecar.is_object() || sidecar.value("kind", std::string()) != "localstt-cancelled-recording") return std::nullopt;
    const auto mode = sidecar.find("mode"), when = sidecar.find("when"), seconds = sidecar.find("seconds");
    if (mode == sidecar.end() || !mode->is_string() || when == sidecar.end() || !when->is_number_integer() || seconds == sidecar.end() || !seconds->is_number()) return std::nullopt;
    KeptInfo info{mode->get<std::string>(), when->get<std::int64_t>(), seconds->get<double>()};
    if (info.mode.empty() || !std::isfinite(info.seconds) || info.seconds < 0) return std::nullopt;
    return info;
}

std::string kept_length_label(double seconds) {
    if (!std::isfinite(seconds) || seconds < 0) seconds = 0;
    if (seconds < 60) return std::to_string(static_cast<long long>(std::lround(seconds))) + " s";
    return elapsed_label(seconds);
}

bool CancelledSlot::keep(std::string mode, std::vector<float> samples, std::int64_t now) {
    KeptRecording recording{std::move(mode), now, std::move(samples)};
    if (recording.seconds() < kept_min_seconds) return false;
    const auto info = recording.info();
    std::vector<float> audio = recording.samples;
    std::uint64_t generation;
    {
        std::lock_guard lock(mutex_);
        generation = ++generation_;
        kept_ = std::move(recording);
    }
    // Written outside the memory lock, so the tray never waits on the disk. A newer keep that
    // got here first wins: an older write never replaces its files.
    std::lock_guard files(files_);
    if (generation_ != generation) return true;
    fs::create_directories(dir_);
    write_wav(wav(), audio);
    auto partial = sidecar();
    partial += L".partial";
    {
        std::ofstream out(partial, std::ios::binary | std::ios::trunc);
        out << kept_sidecar(info).dump(2);
        if (!out) throw std::runtime_error("Cannot write " + utf8(sidecar().wstring()));
    }
    fs::rename(partial, sidecar());
    return true;
}

std::optional<KeptInfo> CancelledSlot::info() const {
    std::lock_guard lock(mutex_);
    if (!kept_) return std::nullopt;
    return kept_->info();
}

std::optional<CancelledSlot::Taken> CancelledSlot::take() {
    std::lock_guard lock(mutex_);
    if (!kept_) return std::nullopt;
    Taken taken{std::move(*kept_), generation_};
    kept_.reset();
    return taken;
}

void CancelledSlot::forget(std::uint64_t generation) {
    std::lock_guard files(files_);
    if (generation_ == generation) remove_files();
}

void CancelledSlot::restore(Taken taken) {
    std::lock_guard lock(mutex_);
    if (!kept_ && generation_ == taken.generation) kept_ = std::move(taken.recording);
}

bool CancelledSlot::expire(std::int64_t now) {
    std::uint64_t generation;
    {
        std::lock_guard lock(mutex_);
        if (!kept_ || !kept_expired(kept_->when, now)) return false;
        kept_.reset();
        generation = ++generation_;
    }
    std::lock_guard files(files_);
    if (generation_ == generation) remove_files();
    return true;
}

CancelledSlot::Loaded CancelledSlot::load(std::int64_t now) {
    std::lock_guard files(files_);
    std::error_code ec;
    if (!fs::exists(sidecar(), ec) && !fs::exists(wav(), ec)) return Loaded::none;
    std::optional<KeptInfo> info;
    try {
        std::ifstream in(sidecar(), std::ios::binary);
        info = parse_kept_sidecar(Json::parse(in, nullptr, false));
    } catch (const std::exception&) {}
    if (!info) { remove_files(); return Loaded::damaged; }
    if (kept_expired(info->when, now)) { remove_files(); return Loaded::expired; }
    KeptRecording recording{info->mode, info->when, {}};
    try {
        const auto shape = wav_shape(wav());
        if (shape.channels != 1) throw std::runtime_error("not mono");
        recording.samples = read_wav(wav(), 0, static_cast<std::size_t>(shape.frames));
    } catch (const std::exception&) { remove_files(); return Loaded::damaged; }
    if (recording.seconds() < kept_min_seconds) { remove_files(); return Loaded::damaged; }
    std::lock_guard lock(mutex_);
    if (kept_) return Loaded::none; // A cancel in this run came first and is newer.
    ++generation_;
    kept_ = std::move(recording);
    return Loaded::kept;
}

void CancelledSlot::remove_files() {
    std::error_code ec;
    fs::remove(wav(), ec);
    fs::remove(sidecar(), ec);
}

AfterJob after_job(bool recovered, bool delivered, bool cancelled) {
    if (recovered) return delivered ? AfterJob::forget : AfterJob::restore;
    return cancelled ? AfterJob::keep : AfterJob::nothing;
}

std::optional<Recovery> recover(CancelledSlot& slot, TurnQueue& turns) {
    auto taken = slot.take();
    if (!taken) return std::nullopt;
    auto mode = recovery_mode(taken->recording.mode);
    return Recovery{std::move(*taken), std::move(mode), turns.take()};
}

}
