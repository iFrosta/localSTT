#include "recordings.hpp"

namespace localstt {

std::uint64_t TurnQueue::take() {
    std::lock_guard lock(mutex_);
    return next_++;
}

bool TurnQueue::wait(std::uint64_t ticket, const std::atomic<bool>& cancel, std::chrono::milliseconds poll) {
    std::unique_lock lock(mutex_);
    while (serving_ != ticket) {
        if (cancel) return false;
        changed_.wait_for(lock, poll);
    }
    return !cancel;
}

void TurnQueue::done(std::uint64_t ticket) {
    {
        std::lock_guard lock(mutex_);
        if (ticket < serving_) return;
        finished_.insert(ticket);
        while (finished_.erase(serving_)) ++serving_;
    }
    changed_.notify_all();
}

std::uint64_t TurnQueue::serving() const {
    std::lock_guard lock(mutex_);
    return serving_;
}

std::size_t TurnQueue::waiting() const {
    std::lock_guard lock(mutex_);
    return static_cast<std::size_t>(next_ - serving_) - finished_.size();
}

bool is_recording(const JobView& job) { return job.phase == Phase::recording && !job.stopped && !job.cancelled; }

std::optional<std::string> start_refusal(bool ready, bool recording, bool commands_enabled, const std::string& mode) {
    if (!ready) return "the model is not ready yet";
    if (recording) return "a recording is already running";
    if (mode == "command" && !commands_enabled) return "voice commands are disabled";
    return std::nullopt;
}

std::string dictation_state(const std::optional<JobView>& active, const std::vector<JobView>& behind) {
    if (active && is_recording(*active)) return active->mode == "command" ? "command" : "recording";
    for (const auto& job : behind) {
        if (job.cancelled || job.phase == Phase::done) continue;
        return job.phase == Phase::cleanup ? "cleanup" : "transcribing";
    }
    return "";
}

}
