#include "evaluation.hpp"
#include "platform.hpp"
#include <cmath>
#include <iostream>
#include <stdexcept>

using namespace localstt;
static void check(bool value, const char* description) {
    if (!value) throw std::runtime_error(description);
}
int main() {
    try {
        const auto dir = fs::temp_directory_path() / ("localstt-eval-test-" + std::to_string(GetCurrentProcessId())) / "eval";
        std::error_code ec;
        fs::remove_all(dir.parent_path(), ec);

        // The audio comes back as it went in: 16 kHz mono, 16-bit.
        std::vector<float> tone(16000);
        for (std::size_t i = 0; i < tone.size(); ++i) tone[i] = 0.5f * std::sin(6.2831853f * 440.0f * float(i) / 16000.0f);
        const auto first = save_evaluation(dir, tone, {{"text", "первая"}, {"model", "large-v3"}}, 2);
        auto decoded = decode_audio(dir / (first + ".wav"));
        check(decoded.size() == tone.size(), "WAV length round-trips");
        double worst = 0;
        for (std::size_t i = 0; i < tone.size(); ++i) worst = std::max(worst, double(std::abs(decoded[i] - tone[i])));
        check(worst < 0.001, "WAV samples round-trip");

        const auto second = save_evaluation(dir, tone, {{"text", "вторая"}}, 2);
        check(second != first && second > first, "Ids are unique and sort by age");
        auto list = list_evaluations(dir);
        check(list.size() == 2 && list[0].id == second && list[1].id == first, "Newest first");
        check(list[1].info.value("text", "") == "первая" && list[1].info.value("model", "") == "large-v3", "Metadata kept");
        check(list[0].info.contains("ts") && list[0].info.value("audio_seconds", 0.0) == 1.0, "Time and length added");
        check(!list[0].reference, "Not checked yet");

        // A checked recording is kept beyond the limit; the oldest unchecked one goes.
        set_evaluation_reference(dir, first, L"  Первая, исправленная.\n");
        const auto third = save_evaluation(dir, tone, {{"text", "третья"}}, 1);
        list = list_evaluations(dir);
        check(list.size() == 2 && list[0].id == third && list[1].id == first, "Unchecked beyond keep are deleted, oldest first");
        check(list[1].reference && *list[1].reference == L"Первая, исправленная.", "Reference stored, trimmed");
        check(!fs::exists(dir / (second + ".wav")) && !fs::exists(dir / (second + ".json")), "All files of a pruned recording go");

        delete_evaluation(dir, first);
        list = list_evaluations(dir);
        check(list.size() == 1 && list[0].id == third && !fs::exists(dir / (first + ".ref.txt")), "Delete removes audio, metadata and reference");

        bool threw = false;
        try { set_evaluation_reference(dir, "..\\config", L"x"); } catch (const std::exception&) { threw = true; }
        check(threw, "Ids cannot name other files");
        threw = false;
        try { set_evaluation_reference(dir, first, L"x"); } catch (const std::exception&) { threw = true; }
        check(threw, "A deleted recording cannot get a reference");
        check(prune_evaluations(dir, 1) == 0 && list_evaluations(dir).size() == 1, "Prune within the limit does nothing");

        fs::remove_all(dir.parent_path(), ec);
        std::cout << "evaluation: ok\n";
        return 0;
    } catch (const std::exception& e) {
        std::cerr << "evaluation: " << e.what() << '\n';
        return 1;
    }
}
