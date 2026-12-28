#include "recordings.hpp"
#include "glow.hpp"
#include <iostream>
#include <mutex>
#include <stdexcept>
#include <thread>
#include <vector>

using namespace localstt;
using namespace std::chrono_literals;
namespace {
void check(bool value, const std::string& description) {
    if (!value) throw std::runtime_error(description);
}

void turns_in_order() {
    // Three recordings; the later ones are quicker to transcribe, yet their text is delivered
    // after the earlier ones, in recording order.
    TurnQueue q;
    std::mutex m;
    std::vector<int> delivered;
    std::vector<std::thread> jobs;
    const std::chrono::milliseconds work[3] = {120ms, 40ms, 5ms};
    for (int i = 0; i < 3; ++i) {
        const auto ticket = q.take();
        jobs.emplace_back([&, i, ticket] {
            Turn turn(q, ticket);
            std::atomic<bool> cancel = false;
            if (!q.wait(ticket, cancel)) return;
            std::this_thread::sleep_for(work[i]);
            std::lock_guard lock(m);
            delivered.push_back(i);
        });
    }
    for (auto& j : jobs) j.join();
    check(delivered == std::vector<int>{0, 1, 2}, "Delivered in recording order");
    check(q.waiting() == 0 && q.serving() == 3, "All turns passed");
}

void cancelled_and_failed_turns() {
    TurnQueue q;
    const auto a = q.take(), b = q.take(), c = q.take();
    // b is cancelled while it waits for a: it passes its turn early.
    std::atomic<bool> cancel_b = true, no = false;
    check(!q.wait(b, cancel_b), "A cancelled job stops waiting");
    q.done(b);
    check(q.serving() == a && q.waiting() == 2, "Its turn is kept for when it comes");
    // a fails (throws): the guard still passes the turn, and c runs right after.
    try { Turn turn(q, a); throw std::runtime_error("engine failed"); } catch (const std::exception&) {}
    check(q.serving() == c, "A failed job and a cancelled one are both passed");
    check(q.wait(c, no), "The next job runs");
    q.done(c);
    q.done(c);
    check(q.waiting() == 0 && q.serving() == 3, "A turn passed twice is harmless");
}

void waiting_does_not_block_recording() {
    // The second recording starts while the first is transcribing: taking a ticket never waits.
    TurnQueue q;
    const auto first = q.take();
    std::atomic<bool> no = false;
    check(q.wait(first, no), "The first job has its turn");
    const auto began = std::chrono::steady_clock::now();
    const auto second = q.take();
    check(std::chrono::steady_clock::now() - began < 50ms && second == first + 1, "A new recording gets its ticket at once");
    std::atomic<bool> released = false;
    std::thread later([&] { std::atomic<bool> c = false; check(q.wait(second, c), "Its turn comes"); released = true; });
    std::this_thread::sleep_for(30ms);
    check(!released, "It is processed only after the first");
    q.done(first);
    later.join();
    check(released, "Then it is");
    q.done(second);
}

void presses() {
    check(!start_refusal(true, false, true, "dictation"), "Idle: a press starts");
    check(start_refusal(false, false, true, "dictation") == "the model is not ready yet", "Loading: refused with the reason");
    check(start_refusal(true, true, true, "dictation") == "a recording is already running", "Already recording");
    check(start_refusal(true, false, false, "command") == "voice commands are disabled" && !start_refusal(true, false, false, "dictation"), "Commands off refuses commands only");
    // Earlier recordings still transcribing, cleaning up or pasting are not "recording".
    for (auto phase : {Phase::queued, Phase::transcribing, Phase::cleanup, Phase::done}) {
        JobView earlier{phase, true, false};
        check(!is_recording(earlier), "A stopped recording is not the active one");
        check(!start_refusal(true, is_recording(earlier), true, "dictation"), "A press while the last one finishes starts a new one");
    }
}

void states() {
    check(dictation_state(std::nullopt, {}).empty(), "Nothing going on: the service's state stands");
    check(dictation_state(JobView{}, {}) == "recording" && dictation_state(JobView{Phase::recording, false, false, "command"}, {}) == "command", "Recording");
    const std::vector<JobView> behind = {{Phase::done, true, false}, {Phase::cleanup, true, false}, {Phase::transcribing, true, false}};
    check(dictation_state(std::nullopt, behind) == "cleanup", "The oldest job still working");
    check(dictation_state(JobView{}, behind) == "recording", "A new recording outranks the jobs behind it");
    check(dictation_state(std::nullopt, {{Phase::transcribing, true, true}}).empty(), "A cancelled job is not shown");
}

void glow_follows_every_end() {
    // The glow is on exactly while is_recording: stopped, cancelled, finished, or a start that
    // failed all leave it off.
    auto glow = [](const std::optional<JobView>& active, double now = 0, double failure_until = 0) {
        GlowInputs in;
        in.dictating = active && is_recording(*active);
        in.now = now;
        in.failure_until = failure_until;
        return choose_glow(in);
    };
    check(glow(JobView{}).show, "Recording: on");
    check(!glow(JobView{Phase::recording, true, false}).show, "Stopped: off at once, while it transcribes");
    check(!glow(JobView{Phase::recording, false, true}).show, "Cancelled (Esc): off");
    check(!glow(JobView{Phase::transcribing, true, true}).show && !glow(JobView{Phase::done, true, false}).show, "Cancelled later, or done: off");
    check(!glow(std::nullopt).show, "Discarded, nothing left: off");
    // A refused start: the red flash for a second, then nothing.
    auto failed = glow(std::nullopt, 5, 5 + failure_glow_seconds);
    check(failed.show && failed.failure, "A start that failed flashes");
    check(!glow(std::nullopt, 6.01, 6).show, "Then goes");
}
}

int main() {
    try {
        turns_in_order();
        cancelled_and_failed_turns();
        waiting_does_not_block_recording();
        presses();
        states();
        glow_follows_every_end();
        std::cout << "Recording queue, press, state and glow tests passed\n";
        return 0;
    } catch (const std::exception& error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
}
