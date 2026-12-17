#include "common.hpp"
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
static std::string read_all(const fs::path& path) { return read_text(path).value_or("<missing>"); }
int main() {
    try {
        auto root = fs::temp_directory_path() / ("localstt-history-test-" + std::to_string(GetCurrentProcessId()));
        fs::create_directories(root);
        const auto path = root / "history.jsonl";

        check(history_keep_days(Json::object()) == 7, "Seven days when the setting is missing");
        check(history_keep_days({{"history_keep", "1d"}}) == 1 && history_keep_days({{"history_keep", "30d"}}) == 30, "Days");
        check(!history_keep_days({{"history_keep", "forever"}}), "Forever keeps everything");
        for (const char* bad : {"7", "d", "0d", "7days", "-1d", "3651d", ""}) {
            bool threw = false;
            try { history_keep_days({{"history_keep", bad}}); } catch (const std::exception&) { threw = true; }
            check(threw, "A malformed history_keep is refused");
        }

        auto now = timestamp(), week = history_cutoff(7), day = history_cutoff(1);
        check(week.size() == 19 && week < day && day < now, "Cutoffs are timestamps in the past, oldest first");

        const std::string old_row = R"({"ts":"2026-01-01T10:00:00","text":"old"})" "\n";
        const std::string edge_row = R"({"ts":"2026-03-01T12:00:00","text":"exactly at the cutoff"})" "\n";
        const std::string new_row = R"({"ts":"2026-03-02T08:30:00","text":"новая запись"})" "\n";
        const std::string undated = R"({"text":"no timestamp"})" "\n" "not json\n";
        write_text(path, old_row + undated + edge_row + new_row);
        auto result = prune_history(path, "2026-03-01T12:00:00");
        check(result.removed == 1 && result.kept == 4 && result.bytes == old_row.size(), "Only the row before the cutoff goes");
        check(read_all(path) == undated + edge_row + new_row, "Kept rows are byte for byte, in order");
        check(!fs::exists(root / "history.jsonl.tmp"), "No temporary file left behind");

        auto before = fs::last_write_time(path);
        result = prune_history(path, "2026-03-01T12:00:00");
        check(result.removed == 0 && fs::last_write_time(path) == before, "Nothing expired leaves the file alone");

        append_json(path, {{"ts", "2026-03-03T09:00:00"}, {"text", "appended"}});
        result = prune_history(path, "2026-03-02T09:00:00");
        check(result.removed == 2 && result.kept == 3, "Rows appended after a prune are pruned too");

        write_text(path, R"({"ts":"2026-03-02T08:30:00","text":"no newline at the end"})");
        result = prune_history(path, "2026-03-03T00:00:00");
        check(result.removed == 1 && read_all(path).empty(), "A last row without a newline is handled");

        check(prune_history(root / "missing.jsonl", now).removed == 0 && !fs::exists(root / "missing.jsonl"), "No file, nothing created");

        fs::remove_all(root);
        std::cout << "history: ok\n";
        return 0;
    } catch (const std::exception& e) {
        std::cerr << "history: " << e.what() << '\n';
        return 1;
    }
}
