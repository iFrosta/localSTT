#pragma once
#include "common.hpp"
#include <algorithm>
#include <optional>
#include <set>
#include <utility>

// Hotkey chords: one naming of a key for config.json, the keyboard hook and the
// settings window. The names are the ones localstt/hotkeys.py writes, so the Python
// and native applications read each other's bindings from the shared config.json.
namespace localstt {
using KeyChord = std::set<std::string>;

// "Control_L" -> "ctrl", "Escape" -> "esc": sides and aliases fold into one name.
std::string normalise_key(std::string_view name);
// Named after the physical key, never what it typed: Ctrl+D is the control
// character 0x04 and a Cyrillic layout turns the same key into another letter.
std::optional<std::string> key_name(unsigned virtual_key);
// "ctrl+shift+win" -> {"ctrl","shift","win"}. Blank means the binding is off.
KeyChord parse_chord(std::string_view text);
// The form written back to config.json: modifiers first, in Windows' order.
std::string format_chord(const KeyChord& keys);
// The form shown in the UI and the log: "Ctrl + Shift + Win", or "Not set".
std::string chord_label(const KeyChord& keys);
std::string chord_label(std::string_view text);

struct Bindings {
    // dictation, cleanup, command; an empty chord is a binding the user cleared.
    std::vector<std::pair<std::string, KeyChord>> modes;
    KeyChord cancel;
    // Starts or stops a conversation recording. Kept apart from the modes: it is a toggle
    // that never joins a dictation's chord tracking, and the cancel key does not touch it.
    KeyChord conversation;
    static Bindings from_config(const Json& config);
    bool toggles_conversation(const KeyChord& held) const { return !conversation.empty() && std::includes(held.begin(), held.end(), conversation.begin(), conversation.end()); }
    // The most specific binding fully held. Bindings overlap on purpose (cleanup is
    // dictation plus Shift), so the longest chord wins.
    std::optional<std::string> match(const KeyChord& held) const;
    bool cancels(const KeyChord& held) const { return !cancel.empty() && std::includes(held.begin(), held.end(), cancel.begin(), cancel.end()); }
    // Whether the key just pressed (`pressed`, now part of `held`) cancels: it has to be a key
    // of the cancel chord, so a cancel key the hook still marks as held (a missed release) never
    // turns another press into a cancel, and a press that holds a dictation chord stops or
    // starts that dictation instead.
    bool cancel_press(const KeyChord& held, const std::optional<std::string>& pressed) const {
        return pressed && cancel.contains(*pressed) && cancels(held) && !match(held);
    }
    // Every key that is part of some binding: delivery waits until these are up.
    KeyChord keys() const;
    // Whether pressing Win now continues a binding, so the Start menu must not see it.
    bool continues_with_win(const KeyChord& held) const;
    bool operator==(const Bindings&) const = default;
};

// Two actions on one chord would leave whichever loses the tie unreachable, and a
// conversation chord that contains a dictation chord (or is part of one) would start both.
// Returns the message to show, or nullopt when the settings can be saved.
std::optional<std::string> hotkey_conflict(const Json& values);

// The keyboard loop's decisions, apart from the recording they drive: which chord starts
// which session, when it stops, and what may still change its mode.
class ChordTracker {
public:
    // idle: nothing recording; recording: a chord would stop it; busy: it is finishing.
    enum class Session { idle, recording, busy };
    // ignored: a fresh chord that did nothing (a recording was finishing), to be logged.
    struct Step { std::optional<std::string> start; bool stop = false; std::optional<std::string> mode; std::optional<std::string> ignored; };
    // held: the keys down now. mode_open: the running session's mode is still being decided
    // (the grace period after its start). tap_seconds: held longer, a release stops it.
    Step tick(const Bindings& bindings, const KeyChord& held, double now, Session session, bool mode_open, double tap_seconds);
    void reset() { matched_.reset(); started_ = false; }
    // While the mode is being decided a sloppy Ctrl+Win then Shift still becomes cleanup,
    // but nothing turns into a voice command or out of one: that takes its own chord,
    // pressed while nothing is recording. A stray Alt never makes a dictation a command.
    static bool may_become(std::string_view from, std::string_view to) { return from != to && from != "command" && to != "command"; }
private:
    std::optional<std::string> matched_;
    KeyChord seen_;
    std::string mode_;
    double pressed_ = 0;
    bool started_ = false;
};

// A cancel request and a chord step from the same tick: the chord wins. A press that stops a
// recording is never also the cancel of it, and a cancel never clears the way for a press to
// start a new one.
inline bool cancel_applies(bool requested, const ChordTracker::Step& step) { return requested && !step.stop && !step.start; }

// Keys the hook still marks as held that Windows reports up: their release was missed (let
// go over an elevated window, or while the screen was locked). A key the hook kept from
// Windows (`hidden`: swallowed, or captured by a settings field) is not asked about, since
// Windows never saw it go down. A key really held stays.
std::vector<unsigned> stale_keys(unsigned count, const std::function<bool(unsigned)>& marked, const std::function<bool(unsigned)>& hidden, const std::function<bool(unsigned)>& down);

// Records one chord: every key pressed until all of them are released again.
class ChordRecorder {
public:
    void press(const std::string& key) { pressed_.insert(key); seen_.insert(key); }
    // True once the last key is up: Ctrl+Shift+Win is three presses and three releases.
    bool release(const std::string& key) { pressed_.erase(key); return !seen_.empty() && pressed_.empty(); }
    const KeyChord& seen() const { return seen_; }
    void clear() { pressed_.clear(); seen_.clear(); }
private:
    KeyChord pressed_, seen_;
};

// While a settings field records a chord the keyboard hook forwards every key to this
// window as capture_message(wParam = virtual key, lParam = 1 when pressed) and acts on
// none of them, or recording Ctrl+Win would start a dictation.
constexpr UINT capture_message = WM_APP + 40;
void set_capture_window(HWND window);
HWND capture_window();
}
