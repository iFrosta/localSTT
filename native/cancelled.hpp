#pragma once
// The last dictation thrown away by a cancel, kept so that a mistaken Esc never costs the
// speech: it can be transcribed later from the tray menu. Only one is kept; a newer cancel
// replaces it. It lives in memory and as a WAV with a small JSON sidecar, so it outlives a
// restart, and it is deleted after a successful recovery or once it is a day old.
#include "common.hpp"
#include "recordings.hpp"
#include <atomic>
#include <cstdint>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace localstt {

constexpr double kept_min_seconds = 1.0;
constexpr std::int64_t kept_max_age_seconds = 24 * 60 * 60;

struct KeptInfo { std::string mode; std::int64_t when = 0; double seconds = 0; };
struct KeptRecording {
    std::string mode;
    std::int64_t when = 0;   // Unix seconds of the cancel.
    std::vector<float> samples; // 16 kHz mono.
    double seconds() const { return static_cast<double>(samples.size()) / 16000; }
    KeptInfo info() const { return {mode, when, seconds()}; }
};

// The mode a recovered recording is transcribed in: cleanup stays cleanup, anything else is
// plain dictation, so recovering a voice command never runs a command.
std::string recovery_mode(std::string_view mode);
bool kept_expired(std::int64_t when, std::int64_t now);
Json kept_sidecar(const KeptInfo& info);
// nullopt for a sidecar that is not ours or is damaged.
std::optional<KeptInfo> parse_kept_sidecar(const Json& sidecar);
// "18 s", "2:05": the length shown in the tray and the log.
std::string kept_length_label(double seconds);

class CancelledSlot {
public:
    explicit CancelledSlot(fs::path dir) : dir_(std::move(dir)) {}
    fs::path wav() const { return dir_ / L"last.wav"; }
    fs::path sidecar() const { return dir_ / L"last.json"; }
    // Keeps the audio of a cancelled recording, replacing the one kept before. Shorter than
    // kept_min_seconds, nothing changes. Also writes the files: call it off the UI thread.
    bool keep(std::string mode, std::vector<float> samples, std::int64_t now);
    std::optional<KeptInfo> info() const;
    struct Taken { KeptRecording recording; std::uint64_t generation = 0; };
    // Takes the recording out for a recovery. Its files stay until forget().
    std::optional<Taken> take();
    // The recovery succeeded: its files go, unless a newer cancel has replaced them.
    void forget(std::uint64_t generation);
    // The recovery was cancelled or failed: it is kept again, unless a newer one is there.
    void restore(Taken taken);
    // Drops a recording older than a day, from memory and disk. True when one was dropped.
    bool expire(std::int64_t now);
    // At start: the recording an earlier run kept, read back from its files.
    enum class Loaded { none, kept, expired, damaged };
    Loaded load(std::int64_t now);
private:
    void remove_files();
    fs::path dir_;
    mutable std::mutex mutex_;  // kept_ and generation_ changes
    std::mutex files_;          // the files on disk
    std::optional<KeptRecording> kept_;
    std::atomic<std::uint64_t> generation_{0};
};

// What happens to a dictation's audio once its job has ended. A recording that was cancelled,
// while recorded or while transcribed, is kept; a recovered one is forgotten once its text
// was delivered and kept again otherwise; anything else needs nothing.
enum class AfterJob { nothing, keep, forget, restore };
AfterJob after_job(bool recovered, bool delivered, bool cancelled);

// A recovery: the recording taken from the slot, the mode to transcribe it in, and its
// place among the dictations (a ticket taken now, so it goes after those already made).
struct Recovery { CancelledSlot::Taken taken; std::string mode; std::uint64_t ticket = 0; };
std::optional<Recovery> recover(CancelledSlot& slot, TurnQueue& turns);

}
