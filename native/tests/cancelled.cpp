#include "cancelled.hpp"
#include <atomic>
#include <cmath>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <thread>

using namespace localstt;
using namespace std::chrono_literals;
namespace {
void check(bool value, const std::string& description) {
    if (!value) throw std::runtime_error(description);
}
std::vector<float> tone(double seconds, float level = .25f) {
    std::vector<float> samples(static_cast<std::size_t>(seconds * 16000));
    for (std::size_t i = 0; i < samples.size(); ++i) samples[i] = (i / 20 % 2 ? level : -level);
    return samples;
}
const std::int64_t t0 = 1'800'000'000;

void keeps_the_last(const fs::path& dir) {
    CancelledSlot slot(dir);
    check(!slot.info(), "an empty slot shows nothing in the tray");
    check(slot.keep("dictation", tone(18), t0), "a cancelled 18 s dictation is kept");
    auto info = slot.info();
    check(info && info->mode == "dictation" && info->when == t0 && std::abs(info->seconds - 18) < .01, "it is kept with its mode, time and length");
    check(fs::exists(slot.wav()) && fs::exists(slot.sidecar()), "and written to disk");
    check(slot.keep("cleanup", tone(3), t0 + 60), "a newer cancel is kept too");
    info = slot.info();
    check(info && info->mode == "cleanup" && info->when == t0 + 60 && std::abs(info->seconds - 3) < .01, "and replaces the one kept before");
    check(!slot.keep("dictation", tone(.9), t0 + 120), "under a second is not kept");
    check(slot.info() && slot.info()->mode == "cleanup", "and leaves the kept one alone");
    check(!slot.keep("dictation", {}, t0 + 120), "an empty recording is not kept");

    CancelledSlot after_restart(dir);
    check(after_restart.load(t0 + 600) == CancelledSlot::Loaded::kept, "a restart finds it again");
    auto taken = after_restart.take();
    check(taken && taken->recording.mode == "cleanup" && taken->recording.samples.size() == 3 * 16000, "with all its audio");
    check(std::abs(taken->recording.samples[0] - tone(3)[0]) < .001f, "and the samples it had (16-bit in the file)");
}

void decides_after_each_job() {
    check(after_job(false, false, true) == AfterJob::keep, "cancel keeps the audio");
    check(after_job(false, true, false) == AfterJob::nothing, "a delivered dictation keeps nothing");
    check(after_job(false, false, false) == AfterJob::nothing, "a failed one neither (it was not cancelled)");
    check(after_job(true, true, false) == AfterJob::forget, "a recovered recording is deleted once delivered");
    check(after_job(true, false, true) == AfterJob::restore && after_job(true, false, false) == AfterJob::restore, "a cancelled or failed recovery keeps it");
    check(recovery_mode("dictation") == "dictation" && recovery_mode("cleanup") == "cleanup", "dictation and cleanup are recovered as themselves");
    check(recovery_mode("command") == "dictation", "a voice command is recovered as plain dictation, never run");
}

void recovers_in_order(const fs::path& dir) {
    CancelledSlot slot(dir);
    TurnQueue turns;
    check(!recover(slot, turns) && turns.waiting() == 0, "nothing kept, nothing queued");
    const auto earlier = turns.take(); // a dictation still being transcribed
    slot.keep("command", tone(5), t0);
    auto job = recover(slot, turns);
    check(job && job->ticket > earlier && job->mode == "dictation", "the recovery is a new job after the earlier one, as dictation");
    check(!slot.info() && !recover(slot, turns), "the slot is cleared, so it cannot be queued twice");
    check(fs::exists(slot.wav()), "its file stays until the text is delivered");
    std::atomic<bool> cancel = false, ran = false;
    std::thread worker([&] { if (turns.wait(job->ticket, cancel)) ran = true; turns.done(job->ticket); });
    std::this_thread::sleep_for(100ms);
    check(!ran, "it waits for the earlier dictation");
    turns.done(earlier);
    worker.join();
    check(ran, "and runs after it");

    // A recovery that is cancelled or fails goes back in the slot, files and all.
    slot.restore(std::move(job->taken));
    check(slot.info() && std::abs(slot.info()->seconds - 5) < .01, "a recovery that did not finish keeps the recording");
    auto again = slot.take();
    // A newer cancel during the recovery: the recovery's success must not delete it.
    slot.keep("dictation", tone(2), t0 + 30);
    slot.forget(again->generation);
    check(fs::exists(slot.wav()) && slot.info(), "a successful recovery never deletes a newer kept recording");
    slot.restore(std::move(*again));
    check(slot.info()->when == t0 + 30, "nor is the older one put back over it");
    auto newest = slot.take();
    slot.forget(newest->generation);
    check(!fs::exists(slot.wav()) && !fs::exists(slot.sidecar()), "a successful recovery deletes its files");
    CancelledSlot fresh(dir);
    check(fresh.load(t0 + 60) == CancelledSlot::Loaded::none, "and a restart finds nothing");
}

void expires(const fs::path& dir) {
    check(!kept_expired(t0, t0 + kept_max_age_seconds - 1) && kept_expired(t0, t0 + kept_max_age_seconds), "a day old is expired");
    CancelledSlot slot(dir);
    slot.keep("dictation", tone(4), t0);
    check(!slot.expire(t0 + 3600) && slot.info(), "an hour old stays");
    check(slot.expire(t0 + kept_max_age_seconds + 1) && !slot.info(), "a day old goes");
    check(!fs::exists(slot.wav()) && !fs::exists(slot.sidecar()), "with its files");
    slot.keep("dictation", tone(4), t0);
    CancelledSlot later(dir);
    check(later.load(t0 + kept_max_age_seconds + 5) == CancelledSlot::Loaded::expired && !later.info(), "at start one a day old is dropped");
    check(!fs::exists(later.wav()) && !fs::exists(later.sidecar()), "and deleted");
}

void sidecar_round_trip(const fs::path& dir) {
    KeptInfo info{"cleanup", t0 + 7, 12.5};
    auto back = parse_kept_sidecar(Json::parse(kept_sidecar(info).dump()));
    check(back && back->mode == "cleanup" && back->when == t0 + 7 && back->seconds == 12.5, "the sidecar round-trips");
    check(!parse_kept_sidecar(Json::object()) && !parse_kept_sidecar(Json{{"mode", "dictation"}, {"when", t0}, {"seconds", 3}}), "a file that is not ours is refused");
    check(!parse_kept_sidecar(Json{{"kind", "localstt-cancelled-recording"}, {"mode", "dictation"}, {"when", "yesterday"}, {"seconds", 3}}), "a damaged one too");
    fs::create_directories(dir);
    { std::ofstream(dir / L"last.json") << "{not json"; std::ofstream(dir / L"last.wav") << "nope"; }
    CancelledSlot slot(dir);
    check(slot.load(t0) == CancelledSlot::Loaded::damaged && !slot.info(), "damaged files are dropped at start");
    check(!fs::exists(slot.wav()) && !fs::exists(slot.sidecar()), "and deleted");
    check(kept_length_label(18.2) == "18 s" && kept_length_label(125) == "2:05", "lengths read as seconds, then minutes");
}
}

int main() {
    const auto root = fs::temp_directory_path() / (L"localstt-cancelled-test-" + std::to_wstring(GetCurrentProcessId()));
    std::error_code ec;
    fs::remove_all(root, ec);
    int code = 0;
    try {
        keeps_the_last(root / L"keep");
        decides_after_each_job();
        recovers_in_order(root / L"recover");
        expires(root / L"expire");
        sidecar_round_trip(root / L"sidecar");
        std::cout << "Cancelled recording tests passed\n";
    } catch (const std::exception& error) {
        std::cerr << error.what() << '\n';
        code = 1;
    }
    fs::remove_all(root, ec);
    return code;
}
