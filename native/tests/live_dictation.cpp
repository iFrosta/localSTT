#include "live_dictation.hpp"
#include <cmath>
#include <deque>
#include <future>
#include <stdexcept>
#include <string>
#include <algorithm>
#include <cstdio>

using namespace localstt;
using namespace std::chrono_literals;

static void check(bool ok, const char* what) { if (!ok) throw std::runtime_error(std::string("Live dictation: ") + what); }
// 100 samples a second keeps the arithmetic readable. Sound where the words are, silence between.
static AudioWindow audio(double seconds, double silence = 0, const std::vector<Word>& words = {}) {
    AudioWindow w{std::vector<float>(std::size_t(std::max(0.0, seconds) * 100)), 100, silence >= LiveDictation::pause_seconds, true, silence};
    for (const auto& word : words)
        for (auto i = std::size_t(word.start * 100); i < std::min(w.mono.size(), std::size_t(word.end * 100)); ++i) w.mono[i] = i % 2 ? .2f : -.2f;
    return w;
}
static Hypothesis say(std::initializer_list<Word> words) {
    Hypothesis h{words, L""}; for (auto& w : h.words) h.text += w.text; return h;
}

// Scripted run: each step is (audio length and trailing silence, what the decoder says).
// After the last step the speaker stops and the final decode says `last`.
struct Script {
    struct Step { double seconds, silence; Hypothesis heard; };
    std::vector<Step> steps; Hypothesis last;
    std::vector<double> offsets; std::wstring typed; std::vector<std::wstring> deliveries;
    std::size_t limit = SIZE_MAX;
    LiveDictation live;
    void run() {
        std::size_t i = 0; bool stopping = false;
        LiveIO io;
        io.capture = [&](double offset, double) { offsets.push_back(offset); if (i < steps.size()) return audio(steps[i].seconds - offset, steps[i].silence, steps[i].heard.words); return audio(steps.back().seconds - offset, 1, last.words); };
        io.recognize = [&](const AudioWindow&) {
            if (i < steps.size()) { auto h = steps[i++].heard; if (i == steps.size()) live.stop(); return h; }
            stopping = true; return last;
        };
        io.deliver = [&](std::wstring_view text) { auto n = std::min(limit, text.size()); typed += text.substr(0, n); deliveries.emplace_back(text.substr(0, n)); return n; };
        live.run(io, 0ms);
        check(stopping, "the final decode ran");
    }
};

int main() {
    try {
        check(normalize_ellipses(L"договоритесь о шине общения и... да.") == L"договоритесь о шине общения и да.", "spoken hesitation");
        check(normalize_ellipses(L"… Да…нет ... Может быть……") == L"Да нет. Может быть.", "leading, internal and final pauses");
        check(normalize_ellipses(L"Что?... Да…! Ну..., ладно...\nПока…") == L"Что? Да! Ну, ладно.\nПока.", "preserve punctuation and line breaks");
        check(normalize_ellipses(L"v1.2.3, 127.0.0.1, 1.5, ../file.txt.") == L"v1.2.3, 127.0.0.1, 1.5, ../file.txt.", "ordinary dots");
        check(normalize_ellipses(L"...…") == L"", "pause only");
        {
            Script s;
            auto heard = say({{L" И...", 0, .4}, {L" да", .8, 1.2}});
            s.steps = {{1.5, 0, heard}, {2, 0, heard}};
            s.last = say({{L" Да", .2, .5}});
            s.run();
            check(!s.deliveries.empty() && s.deliveries.front() == L"И" && s.typed == L"И да" && s.live.text() == s.typed, "defer punctuation between live chunks");
        }
        {
            Script s;
            s.last.text = L"Без… меток. . .";
            s.steps = {{2, 0, s.last}};
            s.run();
            check(s.typed == L"Без меток." && s.live.text() == s.typed, "live fallback without word timestamps");
        }
        {   // A sentence is typed once two decodes agree on it and speech goes on after it.
            Script s;
            s.steps = {{2.0, 0, say({{L" Hello", 0, .4}, {L" there.", .4, .9}, {L" How", 1.3, 1.6}, {L" are", 1.6, 1.9}})},
                       {2.5, 0, say({{L" Hello", 0, .4}, {L" there.", .4, .9}, {L" How", 1.3, 1.6}, {L" are", 1.6, 1.9}, {L" you", 1.9, 2.3}})}};
            s.last = say({{L" How", .2, .5}, {L" are", .5, .8}, {L" you?", .8, 1.2}});
            s.run();
            check(s.deliveries.size() == 2 && s.deliveries[0] == L"Hello there.", "the first sentence is typed on its own");
            check(s.typed == L"Hello there. How are you?" && s.live.text() == s.typed, "nothing retyped, the rest at the end");
            check(s.offsets.size() >= 3 && std::abs(s.offsets[2] - 1.1) < 1e-9, "the cut falls in the middle of the gap after the sentence");
            check(std::abs(s.live.spoken() - (1.1 + 1.2)) < 1e-9, "spoken() is the end of the last committed word");
        }
        {   // Without a period, a capital after an audible gap starts a sentence; a capital without a gap,
            // English "I" and a capital after a comma do not.
            Script s;
            std::initializer_list<Word> heard = {{L" Добрый", 0, .4}, {L" вечер", .4, .8}, {L" Сегодня", 1.3, 1.8}, {L" и", 1.8, 1.9},
                                                 {L" I", 2.3, 2.4}, {L" think,", 2.4, 2.7}, {L" Docker", 3.0, 3.4}, {L" Whisper", 3.4, 3.9}, {L" тоже", 3.9, 4.2}};
            s.steps = {{4.3, 0, say(heard)}, {4.6, 0, say(heard)}};
            s.last = say({{L" Сегодня", .1, .6}, {L" и", .6, .7}, {L" I", 1.1, 1.2}, {L" think,", 1.2, 1.5}, {L" Docker", 1.8, 2.2}, {L" Whisper", 2.2, 2.7}, {L" тоже.", 2.7, 3.0}});
            s.run();
            check(!s.deliveries.empty() && s.deliveries[0] == L"Добрый вечер", "the capital after a gap ends the first sentence, nothing later does");
            check(s.typed == L"Добрый вечер Сегодня и I think, Docker Whisper тоже.", "the rest at the end");
        }
        {   // A period on the last word proves nothing without a pause: audio cut mid-sentence ends with one.
            Script s;
            s.steps = {{1.0, 0, say({{L" One.", 0, .5}})}, {1.5, 0, say({{L" One.", 0, .5}})}};
            s.last = say({{L" One", 0, .5}, {L" more", .5, .9}, {L" thing.", .9, 1.4}});
            s.run();
            check(s.deliveries.size() == 1 && s.typed == L"One more thing.", "nothing typed before the end");
        }
        {   // A pause after it confirms the sentence end.
            Script s;
            s.steps = {{1.5, .7, say({{L" Done.", 0, .6}})}, {2.0, 1.2, say({{L" Done.", 0, .6}})}};
            s.last = say({});
            s.run();
            check(s.deliveries.size() == 1 && s.deliveries[0] == L"Done." && s.typed == L"Done.", "typed during the pause");
        }
        {   // A long pause commits agreed words without punctuation; a short one does not.
            Script s;
            s.steps = {{2.0, .8, say({{L" so", 0, .3}, {L" then", .3, .7}})}, {2.5, .8, say({{L" so", 0, .3}, {L" then", .3, .7}})},
                       {3.5, 1.6, say({{L" so", 0, .3}, {L" then", .3, .7}})}};
            s.last = say({});
            s.run();
            check(s.deliveries.size() == 1 && s.typed == L"so then", "committed only once the pause is long");
        }
        {   // A sentence with no end in sight is committed up to its last agreed comma with a pause after it,
            // and the word after the cut keeps the case the decode that heard the whole sentence gave it.
            Script s;
            std::initializer_list<Word> words = {{L" first,", 0, 5}, {L" second,", 5, 9.7}, {L" third", 10, 21}, {L" fourth", 21, 22}};
            s.steps = {{22.0, 0, say(words)}, {22.5, 0, say(words)}};
            s.last = say({{L" Third", .2, 1}, {L" fourth.", 1, 2}});
            s.run();
            check(s.deliveries.size() == 2 && s.deliveries[0] == L"first, second,", "cut at the comma");
            check(s.typed == L"first, second, third fourth.", "the rest at the end, in the sentence's case");
            check(std::abs(s.offsets[2] - 9.85) < 1e-9, "the cut is in the middle of the pause");
        }
        {   // Typing that takes only part of the text resumes where it stopped.
            Script s; s.limit = 4;
            s.steps = {{2.0, 0, say({{L" Hi.", 0, .4}, {L" Yes", .8, 1.2}})}, {2.5, 0, say({{L" Hi.", 0, .4}, {L" Yes", .8, 1.2}})}};
            s.last = say({{L" Yes.", .2, .6}});
            s.run();
            check(s.typed == L"Hi. Yes." && s.live.delivered() == s.typed.size(), "partial deliveries add up");
        }
        {   // Cancelling while a decode runs types nothing afterwards.
            LiveDictation cancelled;
            std::promise<void> entered, release;
            auto gate = release.get_future();
            LiveIO io;
            io.capture = [](double, double) { return audio(1); };
            io.recognize = [&](const AudioWindow&) -> Hypothesis {
                entered.set_value(); gate.wait(); return say({{L" late.", 0, .5}, {L" too", .6, .9}});
            };
            io.deliver = [](std::wstring_view) -> std::size_t { throw std::runtime_error("Late delivery"); };
            auto worker = std::async(std::launch::async, [&] { cancelled.run(io, 0ms); });
            entered.get_future().wait(); cancelled.cancel(); release.set_value(); worker.get();
            check(cancelled.text().empty() && cancelled.delivered() == 0, "nothing after cancel");
        }
        return 0;
    } catch (const std::exception& e) {
        fprintf(stderr, "%s\n", e.what());
        return 1;
    }
}
