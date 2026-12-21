#include "live_dictation.hpp"
#include <algorithm>
#include <cmath>
#include <cwchar>
#include <optional>
#include <stdexcept>

namespace localstt {
namespace {
std::wstring_view trim(std::wstring_view text) {
    constexpr auto whitespace = L" \r\n\t\v\f\u0085\u00a0\u1680\u2000\u2001\u2002\u2003\u2004"
                                L"\u2005\u2006\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000";
    const auto begin = text.find_first_not_of(whitespace);
    if (begin == text.npos) return {};
    return text.substr(begin, text.find_last_not_of(whitespace) - begin + 1);
}
// Sentence-final punctuation at the end of a word, before any closing quotes or brackets.
bool ends_sentence(std::wstring_view word) {
    word = trim(word);
    while (!word.empty() && std::wstring_view(L"\"'\u201d\u2019\u00bb)]}").find(word.back()) != std::wstring_view::npos) word.remove_suffix(1);
    return !word.empty() && std::wstring_view(L".!?\u2026").find(word.back()) != std::wstring_view::npos;
}
// A word that begins with a capital, the way Whisper starts a sentence even when it leaves
// out the period before it (common in Russian). English "I" is capital mid-sentence too.
bool starts_capital(std::wstring_view word) {
    word = trim(word);
    while (!word.empty() && std::wstring_view(L"\"'\u201c\u2018\u00ab([{").find(word.front()) != std::wstring_view::npos) word.remove_prefix(1);
    if (word.empty()) return false;
    for (auto pronoun : {L"I", L"I'm", L"I'll", L"I've", L"I'd", L"I\u2019m", L"I\u2019ll", L"I\u2019ve", L"I\u2019d"})
        if (word == pronoun || (word.starts_with(pronoun) && std::wstring_view(L",.!?;:").find(word[std::wcslen(pronoun)]) != std::wstring_view::npos)) return false;
    const wchar_t c = word.front();
    return (c >= L'A' && c <= L'Z') || (c >= L'\u0410' && c <= L'\u042f') || c == L'\u0401';
}
wchar_t fold(wchar_t c) {
    if (c >= L'A' && c <= L'Z') return wchar_t(c + 32);
    if (c >= L'\u0410' && c <= L'\u042f') return wchar_t(c + 32);
    if (c == L'\u0401') return L'\u0451';
    return c;
}
bool ends_clause(std::wstring_view word) {
    word = trim(word);
    return !word.empty() && std::wstring_view(L",;:").find(word.back()) != std::wstring_view::npos;
}

// A pause inside a phrase becomes a space. At a sentence boundary keep one period.
// Live input may end in the middle of a phrase, so defer its trailing pause.
bool append_normalized(std::wstring& out, std::wstring_view text) {
    constexpr std::wstring_view spaces = L" \t\u00a0";
    constexpr std::wstring_view punctuation = L",.!?:;)]}\u00bb\u201d";
    const auto start = out.size();
    while (!text.empty()) {
        const auto mark = text.find_first_of(L".\u2026");
        out.append(text.substr(0, mark));
        if (mark == text.npos) break;
        text.remove_prefix(mark);
        std::size_t n = 0, dots = 0;
        while (n < text.size() && (text[n] == L'.' || text[n] == L'\u2026')) {
            dots += text[n++] == L'.' ? 1 : 3;
            while (n < text.size() && spaces.find(text[n]) != spaces.npos) ++n;
        }
        if (dots < 3) {
            out.append(text.substr(0, n));
            text.remove_prefix(n);
            continue;
        }
        while (out.size() > start && spaces.find(out.back()) != spaces.npos) out.pop_back();
        text.remove_prefix(n);
        if (out.empty() || out.back() == L'\n' || out.back() == L'\r') continue;
        const bool period = std::wstring_view(L",.!?:;").find(out.back()) == text.npos;
        if (text.empty()) return period;
        const bool newline = text.front() == L'\n' || text.front() == L'\r';
        if (period && (newline || starts_capital(text))) out += L'.';
        if (!newline && punctuation.find(text.front()) == punctuation.npos) out += L' ';
    }
    return false;
}
}

std::wstring normalize_ellipses(std::wstring_view text) {
    std::wstring out;
    out.reserve(text.size());
    if (append_normalized(out, text)) out += L'.';
    return out;
}

void LiveDictation::stop() {
    std::lock_guard lock(mutex_);
    stopping_ = true;
    changed_.notify_one();
}

void LiveDictation::cancel() {
    std::lock_guard lock(mutex_);
    cancelled_ = true;
    changed_.notify_one();
}

void LiveDictation::append(std::wstring_view part) {
    part = trim(part);
    if (part.empty()) return;
    // Never edit a suffix already typed into the target window.
    if (!text_.empty() && text_.back() == L'.')
        while (!part.empty() && part.front() == L'.') part = trim(part.substr(1));
    if (part.empty()) return;
    if (pending_ellipsis_ && starts_capital(part)) text_ += L'.';
    constexpr std::wstring_view punctuation = L",.!?:;)]}\u2026";
    if (!text_.empty() && punctuation.find(part.front()) == punctuation.npos) text_ += L' ';
    pending_ellipsis_ = append_normalized(text_, part);
}

namespace {
// Pauses in the audio itself, as 20 ms frames below the silence level. Word timestamps
// cannot show them: the alignment stretches a word's end over the pause after it.
struct Quiet {
    std::vector<bool> frames; double frame = 0.02;
    explicit Quiet(const AudioWindow& w) {
        const std::size_t n = std::max<std::size_t>(1, std::size_t(w.sample_rate * frame));
        std::vector<double> rms;
        for (std::size_t i = 0; i + n <= w.mono.size(); i += n) {
            double e = 0; for (std::size_t j = i; j < i + n; ++j) e += double(w.mono[j]) * w.mono[j];
            rms.push_back(std::sqrt(e / n));
        }
        // The configured level, or a tenth of how loud the speech in this window is.
        auto sorted = rms; double loud = 0;
        if (!sorted.empty()) { auto k = sorted.begin() + std::ptrdiff_t(sorted.size() * 9 / 10); std::nth_element(sorted.begin(), k, sorted.end()); loud = *k; }
        const double level = std::max(w.silence_rms, loud * 0.1);
        for (double r : rms) frames.push_back(r < level);
    }
    // The longest silent stretch between from and to (seconds), if one is at least `least` long.
    std::optional<std::pair<double, double>> between(double from, double to, double least) const {
        std::optional<std::pair<double, double>> best;
        const auto first = std::size_t(std::max(0.0, from) / frame), last = std::min(frames.size(), std::size_t(std::max(0.0, to) / frame + 1));
        for (std::size_t i = first; i < last;) {
            if (!frames[i]) { ++i; continue; }
            std::size_t j = i; while (j < last && frames[j]) ++j;
            const double a = i * frame, z = j * frame;
            if (z - a >= least && (!best || z - a > best->second - best->first)) best = {{a, z}};
            i = j;
        }
        return best;
    }
};

bool same_word(std::wstring_view a, std::wstring_view b) {
    a = trim(a); b = trim(b);
    if (a.size() != b.size()) return false;
    for (std::size_t i = 0; i < a.size(); ++i) if (fold(a[i]) != fold(b[i])) return false;
    return true;
}
}

void LiveDictation::accept(Hypothesis result, const AudioWindow& window, double duration, bool flush, const LiveIO& io) {
    auto& words = result.words;
    std::erase_if(words, [&](const Word& w) {
        return trim(w.text).empty() || !(w.start >= 0 && w.start < w.end && w.end <= duration + 0.05);
    });
    if (words.empty()) {
        previous_.clear();
        if (flush || duration >= maximum_window) {
            append(result.text);
            offset_ += duration;
            spoken_ = offset_;
        }
        return;
    }
    std::size_t count = words.size();
    std::optional<double> cut;
    bool sentence = true;
    if (!flush) {
        // Only what this decode and the previous one of the same audio both say is final.
        // Case is ignored: Whisper capitalises whatever word a decode starts with.
        std::size_t stable = 0;
        while (stable < std::min(words.size(), previous_.size()) && same_word(words[stable].text, previous_[stable].text)) ++stable;
        const bool paused = window.reached_tail && window.trailing_pause;
        const Quiet quiet(window);
        // A real pause around the boundary after word i, and the middle of it to cut at.
        auto pause_after = [&](std::size_t i, double least) -> std::optional<double> {
            const double from = words[i].end - 0.3, to = i + 1 < words.size() ? words[i + 1].start + 0.3 : duration;
            if (auto q = quiet.between(from, to, least)) return (q->first + q->second) / 2;
            return std::nullopt;
        };
        // The last sentence end inside the agreed words: sentence-final punctuation with more
        // speech or a pause after it (a period on the very last word without a pause proves
        // nothing: Whisper ends audio cut off mid-sentence with one), or, where Whisper left
        // the period out, as it often does in Russian, a capitalised agreed word after a pause.
        count = 0;
        for (std::size_t i = 0; i < stable; ++i) {
            if (ends_sentence(words[i].text) && (i + 1 < words.size() || paused)) { count = i + 1; cut = pause_after(i, 0.04); }
            else if (i + 1 < stable && !ends_clause(words[i].text) && starts_capital(words[i + 1].text))
                if (auto at = pause_after(i, sentence_pause_seconds)) { count = i + 1; cut = at; }
        }
        // A long pause ends a thought whether or not Whisper punctuated it.
        if (!count && window.reached_tail && window.trailing_silence >= long_pause_seconds && stable == words.size()) { count = stable; cut.reset(); }
        // A sentence that will not end: commit up to its last agreed pause, at a comma if there
        // is one, else all but the last agreed word, before the window outgrows what Whisper
        // decodes at once. The rest of the sentence then starts a decode of its own.
        if (!count && duration >= long_sentence_seconds) {
            std::size_t at_comma = 0, at_pause = 0; std::optional<double> comma_cut, pause_cut;
            for (std::size_t i = 0; i + 1 < stable; ++i)
                if (auto at = pause_after(i, 0.1)) { if (ends_clause(words[i].text)) { at_comma = i + 1; comma_cut = at; } at_pause = i + 1; pause_cut = at; }
            if (at_comma) { count = at_comma; cut = comma_cut; } else if (at_pause) { count = at_pause; cut = pause_cut; }
            else { cut.reset(); count = stable > 1 ? stable - 1 : (duration >= maximum_window ? std::min<std::size_t>(1, words.size()) : 0); }
            sentence = false;
        }
    }
    if (!count) { previous_ = std::move(words); return; }
    // After a cut inside a sentence the next decode starts with a capital the sentence does not
    // have; the decode before the cut, which heard the whole sentence, knew the right case.
    if (continued_ && same_word(words[0].text, *continued_)) words[0].text = *continued_;
    std::wstring part;
    for (std::size_t i = 0; i < count; ++i) part += words[i].text;
    append(io.correct ? io.correct(std::move(part)) : part);
    const double end = words[count - 1].end;
    // Cut in the middle of the pause after the committed word (else halfway to the next
    // word): the next decode starts with that word whole, and none of this one is heard again.
    double at = flush ? duration : cut ? *cut : count < words.size() ? (end + std::max(end, words[count].start)) / 2 : std::min(duration, end + (duration - end) / 2);
    spoken_ = offset_ + end;
    offset_ += std::clamp(at, std::min(end, duration), duration);
    // The rest of this decode is what the next one, of the shortened audio, is compared with.
    previous_.assign(std::make_move_iterator(words.begin() + count), std::make_move_iterator(words.end()));
    continued_.reset();
    if ((!sentence || pending_ellipsis_) && !previous_.empty()) continued_ = std::wstring(trim(previous_[0].text));
    if (flush) previous_.clear();
}

void LiveDictation::deliver(const LiveIO& io) {
    const auto pending = std::wstring_view(text_).substr(delivered_);
    if (pending.empty()) return;
    auto sent = io.deliver(pending);
    if (sent > pending.size()) throw std::runtime_error("Invalid delivery count");
    delivered_ += sent;
}

void LiveDictation::run(const LiveIO& io, std::chrono::milliseconds poll) {
    for (;;) {
        std::unique_lock lock(mutex_);
        if (cancelled_) return;
        const bool final = stopping_;
        lock.unlock();
        auto window = io.capture(offset_, maximum_window);
        if (window.sample_rate <= 0) throw std::runtime_error("Invalid sample rate");
        const double duration = double(window.mono.size()) / window.sample_rate;
        if (duration >= (final ? 0.15 : 0.5)) {
            auto result = io.recognize(window);
            lock.lock();
            if (cancelled_) return;
            accept(std::move(result), window, duration, window.reached_tail && final, io);
        } else {
            lock.lock();
            if (cancelled_) return;
        }
        // Serializing delivery with cancellation prevents late keystrokes after cancel returns.
        // UI delivery must return promptly, reporting only the accepted UTF-16 code units.
        if (final && duration < 0.15 && pending_ellipsis_) text_ += L'.';
        deliver(io);
        if (final && duration < 0.15) return;
        changed_.wait_for(lock, poll, [&] { return stopping_ || cancelled_; });
    }
}
}
