#include "dictionary.hpp"
#include <fstream>
#include <iostream>
#include <stdexcept>

using namespace localstt;
static void check(bool value, const char* description) {
    if (!value) throw std::runtime_error(description);
}
static void write_text(const fs::path& path, std::string_view text) {
    std::ofstream out(path, std::ios::binary | std::ios::trunc);
    out << text;
    if (!out) throw std::runtime_error("Could not write a test file");
}
int main(int argc, char** argv) {
    try {
        auto root = fs::temp_directory_path() / ("localstt-dictionary-test-" + std::to_string(GetCurrentProcessId()));
        fs::create_directories(root / "state");
        const auto path = root / "dictionary.json";

        auto missing = Dictionary::load(path);
        check(missing.initial_prompt().empty() && missing.apply(L"cuda") == L"cuda", "Missing file is an empty dictionary");
        check(!missing.stale(path), "A file still missing is not stale");

        write_json(path, {{"terms", {"Whisper", "CUDA"}},
                          {"replacements", {{"kuda", "CUDA"}, {"docker compose", "Docker Compose"}, {"docker", "Docker"},
                                            {"гит хаб", "GitHub"}}}});
        check(missing.stale(path), "A file that appeared is stale");
        auto dictionary = Dictionary::load(path);
        check(dictionary.initial_prompt() == "We talk about Whisper, CUDA.", "Language-neutral prompt");
        check(dictionary.term_count() == 2 && dictionary.replacement_count() == 4, "Counts");
        check(dictionary.apply(L"Kuda and docker compose up") == L"CUDA and Docker Compose up", "Longest phrase first, any case");
        check(dictionary.apply(L"kudalike pre-kuda kuda.") == L"kudalike pre-kuda CUDA.", "Whole words only, hyphen joins words");
        check(dictionary.apply(L"открой Гит Хаб") == L"открой GitHub", "Cyrillic replacements");
        check(!dictionary.stale(path), "Unchanged file is current");

        write_json(path, {{"terms", {"Whisper", "CUDA", "Ollama"}}, {"replacements", Json::object()}});
        check(dictionary.stale(path), "An edit makes it stale");
        check(dictionary.stale(root / "state" / "dictionary.json"), "Another file makes it stale");
        dictionary = Dictionary::load(path);
        check(dictionary.initial_prompt().ends_with("Ollama.") && dictionary.apply(L"kuda") == L"kuda", "Reloaded contents");

        std::string terms = "[";
        for (int i = 0; i < 100; ++i) terms += std::string(i ? "," : "") + "\"Термин" + std::to_string(i) + "\"";
        write_text(path, terms + "]");
        check(Dictionary::load(path).initial_prompt().empty(), "A list instead of an object is empty, not a crash");
        write_json(path, {{"terms", Json::parse(terms + "]")}});
        dictionary = Dictionary::load(path);
        // 27 prefix characters, 100 terms of 7-8 Cyrillic letters and digits, 99 separators.
        check(dictionary.prompt_overflow() > 0 && dictionary.prompt_overflow() < dictionary.initial_prompt().size() - prompt_char_budget,
              "Overflow counts characters, not UTF-8 bytes");
        write_text(path, "{ not json");
        check(Dictionary::load(path).initial_prompt().empty(), "Malformed JSON is an empty dictionary");

        Config config(root / "state", root);
        check(config.user_file(L"dictionary.json") == path, "Bundled copy when the user has none");
        write_json(root / "state" / "dictionary.json", {{"terms", {"Mine"}}});
        check(config.user_file(L"dictionary.json") == root / "state" / "dictionary.json", "The user's copy wins");
        check(config.editable_file(L"cleanup-prompt.txt") == root / "state" / "cleanup-prompt.txt", "Nothing to edit in place");

        const auto prompt = root / "cleanup-prompt.txt";
        check(load_cleanup_prompt(prompt) == default_cleanup_prompt(), "Missing prompt uses the built-in one");
        write_text(prompt, " \r\n\t ");
        check(load_cleanup_prompt(prompt) == default_cleanup_prompt(), "Empty prompt uses the built-in one");
        write_text(prompt, "\xEF\xBB\xBF  Summarise in German.\r\nKeep names.\r\n");
        check(load_cleanup_prompt(prompt) == "Summarise in German.\nKeep names.", "BOM, CRLF and surrounding whitespace normalised");
        check(config.editable_file(L"cleanup-prompt.txt") == prompt, "A writable install folder is edited in place");
        if (argc > 1) {
            // The prompt shipped in the repository must stay what the Python app uses too.
            auto shipped = read_text(fs::path(argv[1]) / "cleanup-prompt.txt");
            check(shipped.has_value(), "cleanup-prompt.txt ships with the application");
            check(load_cleanup_prompt(fs::path(argv[1]) / "cleanup-prompt.txt") == default_cleanup_prompt(),
                  "Built-in prompt matches cleanup-prompt.txt");
            auto shipped_dictionary = Dictionary::load(fs::path(argv[1]) / "dictionary.json");
            check(shipped_dictionary.term_count() > 0 && shipped_dictionary.prompt_overflow() == 0, "Shipped dictionary fits Whisper's prompt");
        }
        // Subtitle credits Whisper writes over silence are dropped; dictated text is not.
        for (std::wstring_view credit : {L" Субтитры создал DimaTorzok", L"Субтитры сделал DimaTorzok.", L"СУБТИТРЫ ПОДГОТОВИЛ Алексей",
                                         L"Редактор субтитров А.Синецкая Корректор А.Егорова", L"Продолжение следует...",
                                         L" Спасибо за просмотр!", L"Thanks for watching!", L"Subtitles by the Amara.org community"})
            check(is_hallucination(credit), "Subtitle credit is a hallucination");
        for (std::wstring_view speech : {L"Субтитры не работают в плеере", L"Продолжение следует завтра утром",
                                         L"Спасибо за просмотр и за отзыв о ролике", L"Субтитры", L"", L"  ", L"Thanks for the review"})
            check(!is_hallucination(speech), "Dictated text is kept");
        check(is_hallucination(std::string_view("\xd0\xa1\xd1\x83\xd0\xb1\xd1\x82\xd0\xb8\xd1\x82\xd1\x80\xd1\x8b \xd1\x81\xd0\xbe\xd0\xb7\xd0\xb4\xd0\xb0\xd0\xbb DimaTorzok")),
              "UTF-8 decoder output is checked");
        check(!is_hallucination(std::string_view("\xd0")), "A segment cut inside a UTF-8 sequence is kept");

        // Repetition loops: the owner's "main на native-cpp" came back as "мейн-эн-эн-эн-…".
        std::wstring loop = L"Смержи мейн";
        for (int i = 0; i < 200; ++i) loop += L"-эн";
        check(compression_ratio(utf8(loop)) > repetition_ratio_limit, "A repetition loop compresses far beyond 2.4");
        for (const wchar_t* speech : {L"Слушай, прикольно, я увидел, я правильно понимаю, что ты импортируешь это просто через скрипт?",
                                      L"The validator restarted at seven forty in the morning after the upgrade to version four point five."})
            check(compression_ratio(utf8(speech)) < repetition_ratio_limit, "Ordinary dictation is not a loop");
        check(collapse_repeats(loop) == L"Смержи мейн-эн", "A runaway loop keeps one copy");
        check(collapse_repeats(L"Linux, Linux, Linux, Linux, Linux, Linux, Linux") == L"Linux, Linux", "Repeated words keep one copy");
        for (const wchar_t* kept : {L"нет, нет, нет", L"ха-ха-ха", L"1000000 и 0000000", L"Ну.......", L"aaaa bbbb"})
            check(collapse_repeats(kept) == kept, "Short repeats, digits and punctuation stay");
        // The term list takes what fits its budget from the top; the transcript fills the rest
        // of a window's prompt and never pushes the terms out.
        write_json(path, {{"terms", {"Claude", "Kimi", "tmux", "LocalSTT"}}});
        dictionary = Dictionary::load(path);
        const auto characters = [](const std::string& prompt) { return prompt.size(); };
        check(dictionary.terms_that_fit(characters, {}, 1000) == 4, "Everything fits a large budget");
        check(dictionary.terms_that_fit(characters, {}, dictionary.initial_prompt(2).size()) == 2 &&
              dictionary.initial_prompt(2) == "We talk about Claude, Kimi.", "The first terms are kept");
        check(dictionary.terms_that_fit(characters, {}, 5) == 0 && dictionary.initial_prompt(0).empty(), "Nothing fits: no prompt");
        check(dictionary.initial_prompt(2, "ru") == "Говорим о Claude, Kimi." &&
              dictionary.initial_prompt(2, "en") == dictionary.initial_prompt(2), "Russian lead-in for Russian only");
        check(dictionary.terms_that_fit(characters, "ru", dictionary.initial_prompt(3, "ru").size()) == 3, "Fitted in the language asked for");
        // A term another one holds as a whole word is said once; the file keeps both.
        write_json(path, {{"terms", {"Claude", "Claude Code", "git", "GitHub", "block", "block-engine", "CLAUDE", "Windows", "Windows Terminal"}}});
        dictionary = Dictionary::load(path);
        check(dictionary.initial_prompt(std::numeric_limits<std::size_t>::max(), "ru") ==
                  "Говорим о Claude Code, git, GitHub, block, block-engine, Windows Terminal." && dictionary.term_count() == 9,
              "Contained and repeated terms are left out of the prompt only");
        check(dictionary.initial_prompt(1) == "We talk about Claude.", "Only terms in the prompt count as containers");
        check(window_prompt({1, 2}, {7, 8, 9}, 4) == std::vector<std::size_t>{1, 2, 8, 9}, "Terms first, newest text after");
        check(window_prompt({1, 2}, {}, 4) == std::vector<std::size_t>{1, 2} && window_prompt({}, {7, 8, 9}, 2) == std::vector<std::size_t>{8, 9},
              "Either part alone");
        check(window_prompt({1, 2, 3}, {7}, 2) == std::vector<std::size_t>{1, 2}, "Terms longer than the window are cut at its end");
        // Removing from Settings: backed up, logged, blocked, the rest left as it was.
        {
            const auto state = root / "edit-state";
            fs::create_directories(state);
            write_text(root / "dictionary-blocklist.txt", "# shipped\nhaha*");
            const auto file = state / "dictionary.json";
            write_text(file, "{\"terms\": [\"Claude\", \"BE\", \"Kimi\"], \"auto_terms\": [\"BE\"], "
                             "\"replacements\": {\"zz\": \"Z\", \"Клод\": \"Claude\", \"aa\": \"A\"}}");
            check(remove_term(file, state, root, "BE"), "Automatic term removed");
            auto data = read_json(file);
            check(data["terms"] == Json::array({"Claude", "Kimi"}) && !data.contains("auto_terms"), "Only that term goes");
            auto blocklist = read_text(state / "dictionary-blocklist.txt").value_or("");
            check(blocklist == "# shipped\nhaha*\nbe\n", "Blocked in the user's copy of the shipped list");
            check(!remove_term(file, state, root, "Nobody") && read_text(state / "dictionary-blocklist.txt")->ends_with("be\nnobody\n"),
                  "An absent term is still blocked");
            check(remove_replacement(file, state, "Клод") && !remove_replacement(file, state, "Клод"), "Replacement removed once");
            auto text = read_text(file).value_or("");
            check(text.find("\"zz\"") < text.find("\"aa\"") && text.find("Клод") == std::string::npos, "Key order kept");
            auto changes = read_text(dictionary_changes(state)).value_or("");
            check(changes.find("removed by you: BE (blocked)") != std::string::npos &&
                  changes.find("removed replacement by you: Клод → Claude") != std::string::npos, "Changes logged");
            std::size_t backups = 0;
            for (auto& entry : fs::directory_iterator(state / "dictionary-backups")) backups += entry.path().extension() == ".json";
            check(backups >= 1, "Backed up before writing");
        }
        // Detection answers with a language the user allows, whatever ranks first overall.
        const std::vector<std::pair<std::string, float>> ranked{{"<|ja|>", .5f}, {"<|en|>", .3f}, {"<|ru|>", .2f}};
        check(pick_language(ranked, Json::array({"ru", "en", "auto"})) == "en", "Most likely allowed language");
        check(pick_language(ranked, Json::array({"auto", "ru"})) == "ru", "auto in the list is not a language");
        check(pick_language(ranked, Json::array({"auto"})) == "ja" && pick_language(ranked, Json()) == "ja", "No restriction");
        check(pick_language({{"ja", .9f}}, Json::array({"ru"})) == "ja", "Nothing allowed was ranked: the top one");
        fs::remove_all(root);
        std::cout << "Dictionary, cleanup prompt and user file tests passed\n";
        return 0;
    } catch (const std::exception& error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
}
