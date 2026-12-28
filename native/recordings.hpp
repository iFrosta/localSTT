#pragma once
// Dictation recordings and the work after them, apart from the devices and the engine.
//
// Capture never waits: a press starts a recording whenever none is being recorded, even
// while earlier ones are still being transcribed, cleaned up or pasted. Their processing
// takes turns in the order the recordings were made, so text arrives in that order too.
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <mutex>
#include <set>
#include <optional>
#include <string>
#include <vector>

namespace localstt {

// Turns for processing, handed out in recording order. Every ticket taken must be passed
// on with done() exactly once, in its turn or not (a cancelled recording passes early);
// the turn then moves past it.
class TurnQueue {
public:
    std::uint64_t take();
    // Waits until it is this ticket's turn. False when `cancel` was set first.
    bool wait(std::uint64_t ticket, const std::atomic<bool>& cancel, std::chrono::milliseconds poll = std::chrono::milliseconds(50));
    void done(std::uint64_t ticket);
    std::uint64_t serving() const;
    std::size_t waiting() const; // Tickets taken and not yet done.
private:
    mutable std::mutex mutex_;
    std::condition_variable changed_;
    std::uint64_t next_ = 0, serving_ = 0;
    std::set<std::uint64_t> finished_;
};

// Passes the turn on however the job ends: returned, cancelled or thrown.
class Turn {
public:
    Turn(TurnQueue& queue, std::uint64_t ticket) : queue_(queue), ticket_(ticket) {}
    ~Turn() { queue_.done(ticket_); }
    Turn(const Turn&) = delete;
    Turn& operator=(const Turn&) = delete;
private:
    TurnQueue& queue_;
    std::uint64_t ticket_;
};
// One dictation as the tray sees it. A recording stopped or cancelled is no longer the
// active one, whatever its work behind it is doing.
enum class Phase { recording, queued, transcribing, cleanup, done };
struct JobView {
    Phase phase = Phase::recording;
    bool stopped = false, cancelled = false;
    std::string mode = "dictation";
};
bool is_recording(const JobView& job);

// Why a press cannot start a recording, or nothing when it can. Earlier recordings still
// being transcribed, cleaned up or pasted are no reason.
std::optional<std::string> start_refusal(bool ready, bool recording, bool commands_enabled, const std::string& mode);

// The tray's state word: the active recording first, then the oldest job still working,
// else empty (the service's own state stands).
std::string dictation_state(const std::optional<JobView>& active, const std::vector<JobView>& behind);

}
