#pragma once
#include "common.hpp"
#include <functional>
#include <limits>
#include <optional>
#include <utility>
#include <vector>

// The text files a user edits to steer recognition and cleanup: dictionary.json and
// cleanup-prompt.txt. Both are re-read when they change, so an edit takes effect on the
// next dictation rather than the next restart.
namespace localstt {
// Whisper gives the prompt half of its 448-token window and silently drops the rest.
// Roughly three characters per token for mixed Cyrillic and Latin, kept pessimistic.
constexpr std::size_t prompt_char_budget = 600;
// The same limit in tokens: 224 less <|startofprev|>. Whisper keeps the newest tokens.
constexpr std::size_t prompt_token_window = 223;
// The share of it the term list may take; the rest (47 tokens, a sentence or so) carries
// the text already transcribed into the next 30-second window.
constexpr std::size_t prompt_term_budget = 176;

class Dictionary {
public:
    // A missing or malformed file is an empty dictionary, never a failed start.
    static Dictionary load(const fs::path& path);
    // Whether `current` is another file, or this one changed since it was read.
    bool stale(const fs::path& current) const;
    // "Terms: ..." with the first `terms` terms. Russian gets a Russian lead-in: Whisper
    // copies the prompt's style, and a Russian line with the names in Latin letters is what
    // a Russian transcript full of English names should look like. A term that another
    // one already holds as a whole word (Claude in Claude Code) is not repeated. The list
    // keeps its commas: without them Whisper took the names for a heading and answered in
    // capitals, and recognised fewer of them.
    std::string initial_prompt(std::size_t terms = std::numeric_limits<std::size_t>::max(), std::string_view language = {}) const;
    // Characters past what Whisper will actually read, or 0.
    std::size_t prompt_overflow() const;
    // How many terms, from the top of the list, fit `budget` tokens as `count` measures
    // the prompt. The ones after that are left out.
    std::size_t terms_that_fit(const std::function<std::size_t(const std::string&)>& count, std::string_view language = {},
                               std::size_t budget = prompt_term_budget) const;
    // Replacements, longest phrase first, case-insensitive, on whole words only.
    std::wstring apply(std::wstring text) const;
    std::size_t term_count() const { return terms_.size(); }
    std::size_t replacement_count() const { return replacements_.size(); }
private:
    using Stamp = std::pair<fs::file_time_type, std::uintmax_t>;
    static std::optional<Stamp> stamp(const fs::path& path);
    fs::path source_;
    std::optional<Stamp> stamp_;
    std::vector<std::string> terms_;
    std::vector<std::pair<std::wstring, std::wstring>> replacements_;
};

// The instructions the cleanup model is given. Read on every cleanup: the point of an
// editable prompt is trying a wording and hearing the result straight away. An
// unreadable or empty file falls back to the built-in prompt.
std::string default_cleanup_prompt();
std::string load_cleanup_prompt(const fs::path& path);

// Whisper learned from subtitled video, and over a pause or background noise it can
// write the credits it saw there: "Субтитры создал DimaTorzok", "Продолжение следует",
// "Thanks for watching". True when a whole decoded segment is one of those, so the
// segment is dropped instead of typed. Only whole segments are matched: the same words
// inside a longer dictated sentence are kept.
bool is_hallucination(std::wstring_view segment);
// The same for decoder output. A segment cut inside a UTF-8 sequence is never dropped.
bool is_hallucination(std::string_view utf8_segment);
// Whisper's sign of a repetition loop: the decoded text's UTF-8 bytes over their deflate
// size (Whisper uses zlib; Windows' MSZIP is deflate too). Above repetition_ratio_limit a
// decode is retried at a higher temperature, as Whisper does.
double compression_ratio(std::string_view utf8_text);
inline constexpr double repetition_ratio_limit = 2.4;
// The last resort for a loop that survives every retry: six or more copies in a row of the
// same 1-30 characters, containing a letter, keep one ("мейн-эн-эн-эн-…" -> "мейн-эн").
std::wstring collapse_repeats(std::wstring_view text);

// The prompt of one 30-second window: the pinned terms first, then as much of the text
// already transcribed as still fits, newest last. Text never pushes the terms out.
std::vector<std::size_t> window_prompt(const std::vector<std::size_t>& terms, const std::vector<std::size_t>& text,
                                       std::size_t window = prompt_token_window);

// The files Settings -> Dictionary shares with the daily update (update_dictionary_terms.py),
// all in the state folder beside the user's dictionary.json. The blocklist lists words the
// update must never add; the user's copy is made from the shipped one when first needed.
fs::path dictionary_blocklist(const fs::path& state, const fs::path& install);
fs::path dictionary_changes(const fs::path& state);
// Removes `term` from "terms" and "auto_terms", and blocks it so the daily update does not
// add it back. dictionary.json is copied to dictionary-backups first and the change is
// logged. False when the term was not there (it is blocked all the same).
bool remove_term(const fs::path& dictionary, const fs::path& state, const fs::path& install, const std::string& term);
// Removes the replacement for `phrase`, the same way. False when there was none.
bool remove_replacement(const fs::path& dictionary, const fs::path& state, const std::string& phrase);

// Language detection ranks every language Whisper knows. The answer is the most likely
// one that allowed_languages lists, so Russian speech full of English names is never
// decoded as Japanese. Codes may be bare ("ru") or tokens ("<|ru|>"). When the list
// names no language (only "auto", or nothing), the top one wins.
std::string pick_language(const std::vector<std::pair<std::string, float>>& ranked, const Json& allowed);
}
