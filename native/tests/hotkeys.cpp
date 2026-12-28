#include "hotkeys.hpp"
#include <array>
#include <iostream>
#include <stdexcept>

using namespace localstt;
static void check(bool value, const char* description) {
    if (!value) throw std::runtime_error(description);
}
int main() {
    try {
        check(normalise_key(" Ctrl_L ") == "ctrl" && normalise_key("alt_gr") == "alt", "Sided modifiers fold to one name");
        check(normalise_key("control") == "ctrl", "Control alias");
        check(normalise_key("cmd_r") == "win" && normalise_key("Super") == "win", "Windows key aliases");
        check(normalise_key("Escape") == "esc" && normalise_key("Return") == "enter", "Named key aliases");
        check(normalise_key("caps lock") == "caps_lock", "Spaces become underscores");
        check(normalise_key("page_l") == "page_l", "Only modifiers lose a side suffix");

        check(parse_chord("ctrl+shift+win") == KeyChord{"ctrl", "shift", "win"}, "Chord parsing");
        check(parse_chord(" Ctrl + Win ") == KeyChord{"ctrl", "win"}, "Chord parsing tolerates spacing and case");
        check(parse_chord("").empty() && parse_chord("+").empty(), "Blank chord is off");
        check(format_chord({"win", "f8", "shift", "ctrl"}) == "ctrl+shift+win+f8", "Modifiers first, in Windows order");
        check(format_chord(parse_chord("alt+ctrl")) == "ctrl+alt", "Round trip normalises order");
        check(chord_label("ctrl+shift+win") == "Ctrl + Shift + Win", "Label of the default cleanup chord");
        check(chord_label("f8") == "F8" && chord_label("d") == "D", "Single keys and function keys upper-case");
        check(chord_label("ctrl+page_up") == "Ctrl + Page Up", "Other names are title-cased");
        check(chord_label("caps_lock") == "Caps Lock" && chord_label("num1") == "Num1", "Known labels");
        check(chord_label("") == "Not set", "Empty binding label");

        check(key_name(VK_LCONTROL) == "ctrl" && key_name(VK_RMENU) == "alt" && key_name(VK_RWIN) == "win", "Modifier names");
        check(key_name('D') == "d" && key_name('7') == "7" && key_name(VK_NUMPAD3) == "num3", "Letters, digits, numpad");
        check(key_name(VK_F12) == "f12" && key_name(VK_ESCAPE) == "esc" && key_name(VK_OEM_COMMA) == ",", "Function, escape, punctuation");
        check(!key_name(VK_ADD) && !key_name(0xff), "Unnameable keys");

        Json config = {{"hotkey_dictation", "ctrl+win"}, {"hotkey_cleanup", "ctrl+shift+win"},
                       {"hotkey_command", "ctrl+alt+win"}, {"hotkey_cancel", "esc"}, {"cancel_on_escape", true}};
        auto bindings = Bindings::from_config(config);
        check(bindings.match({"ctrl", "win"}) == "dictation", "Dictation chord");
        check(bindings.match({"ctrl", "shift", "win"}) == "cleanup", "Longest chord wins");
        check(bindings.match({"ctrl", "alt", "win"}) == "command", "Command chord");
        check(bindings.match({"ctrl", "win", "d"}) == "dictation", "Extra keys still hold the chord");
        check(!bindings.match({"ctrl"}) && !bindings.match({"shift", "win"}), "Partial chords do not match");
        check(bindings.cancels({"esc"}) && bindings.cancels({"esc", "ctrl"}) && !bindings.cancels({"ctrl"}), "Cancel chord");
        check(bindings.keys() == KeyChord{"alt", "ctrl", "shift", "win"}, "Chord keys");

        config["hotkey_dictation"] = "f8";
        config["hotkey_cleanup"] = "";
        config["cancel_on_escape"] = false;
        bindings = Bindings::from_config(config);
        check(bindings.match({"f8"}) == "dictation", "Custom push-to-talk key");
        check(!bindings.match({"ctrl", "shift", "win"}), "A cleared binding matches nothing");
        check(!bindings.cancels({"esc"}), "Cancel disabled by its switch");
        check(!(bindings == Bindings::from_config(Json{{"hotkey_dictation", "ctrl+win"}})), "Changed bindings compare unequal");

        Json values = {{"hotkey_dictation", "ctrl+win"}, {"hotkey_cleanup", "ctrl+shift+win"},
                       {"hotkey_command", "ctrl+alt+win"}, {"hotkey_cancel", "esc"}, {"cancel_on_escape", true}};
        check(!hotkey_conflict(values), "Defaults do not conflict");
        values["hotkey_command"] = "win+ctrl";
        auto conflict = hotkey_conflict(values);
        check(conflict && *conflict == "Dictation and Voice command would share Ctrl + Win", "Same chord in another order conflicts");
        values["hotkey_command"] = "";
        values["hotkey_cleanup"] = "";
        check(!hotkey_conflict(values), "Two cleared bindings do not conflict");
        values["hotkey_cancel"] = "ctrl+win";
        check(hotkey_conflict(values).has_value(), "Cancel conflicts with an action");
        values["cancel_on_escape"] = false;
        check(!hotkey_conflict(values), "A disabled cancel key cannot conflict");

        // The conversation toggle stays apart from the modes: no shared chord, and neither may
        // contain the other, or one press would fire both.
        Json conversation = {{"hotkey_dictation", "ctrl+win"}, {"hotkey_cleanup", "ctrl+shift+win"}, {"hotkey_command", "ctrl+alt+win"},
                             {"hotkey_cancel", "esc"}, {"cancel_on_escape", true}, {"hotkey_conversation", "ctrl+alt+shift+r"}};
        check(!hotkey_conflict(conversation), "The default conversation chord conflicts with nothing");
        check(!hotkey_conflict(default_config()), "The shipped defaults conflict with nothing");
        conversation["hotkey_conversation"] = "ctrl+win+r";
        conflict = hotkey_conflict(conversation);
        check(conflict && conflict->find("Conversation recording and Dictation overlap") == 0, "A conversation chord containing dictation's overlaps");
        conversation["hotkey_conversation"] = "win+ctrl+alt";
        check(hotkey_conflict(conversation).has_value(), "A conversation chord equal to the command chord conflicts");
        conversation["hotkey_conversation"] = "win";
        check(hotkey_conflict(conversation).has_value(), "A conversation chord inside a mode chord overlaps");
        conversation["hotkey_conversation"] = "esc";
        check(hotkey_conflict(conversation).has_value(), "The cancel key cannot toggle a conversation");
        conversation["hotkey_conversation"] = "f9";
        check(!hotkey_conflict(conversation), "An unrelated key is fine");
        conversation["hotkey_conversation"] = "ctrl+alt+shift+r";
        auto toggles = Bindings::from_config(conversation);
        check(toggles.toggles_conversation({"ctrl", "alt", "shift", "r"}) && !toggles.toggles_conversation({"ctrl", "alt", "r"}), "Conversation chord");
        check(!toggles.match({"ctrl", "alt", "shift", "r"}), "The conversation chord is no dictation mode");
        check(!Bindings::from_config(config).toggles_conversation({"ctrl", "alt", "shift", "r"}), "No binding, no toggle");

        ChordRecorder recorder;
        recorder.press("ctrl");
        recorder.press("shift");
        check(!recorder.release("shift"), "Chord incomplete while a key is held");
        recorder.press("win");
        check(!recorder.release("ctrl"), "Still holding Win");
        check(recorder.release("win"), "Complete once every key is up");
        check(format_chord(recorder.seen()) == "ctrl+shift+win", "Recorder keeps every key seen");
        recorder.clear();
        check(!recorder.release("enter"), "A stray release records nothing");

        set_capture_window(reinterpret_cast<HWND>(1));
        check(capture_window() == reinterpret_cast<HWND>(1), "Capture target set");
        set_capture_window(nullptr);
        check(!capture_window(), "Capture target cleared");

        // The keyboard loop: what starts, stops and changes a session.
        {
            Bindings b;
            b.modes = {{"dictation", {"ctrl", "win"}}, {"cleanup", {"ctrl", "shift", "win"}}, {"command", {"ctrl", "alt", "win"}}};
            using S = ChordTracker::Session;
            const double tap = .45, grace = .2;
            // A session driven by ticks, as the app drives it: a stopped recording steps aside at
            // once (its transcription goes on behind it), so the loop is idle again.
            struct Run {
                ChordTracker t; const Bindings& b; S session = S::idle; double started = -1, now = 0; std::string mode; int starts = 0, stops = 0, ignored = 0;
                void at(double time, KeyChord held, double tap_seconds = .45, double grace_seconds = .2) {
                    now = time;
                    auto step = t.tick(b, held, now, session, session == S::recording && now - started < grace_seconds, tap_seconds);
                    if (step.stop) { check(session == S::recording, "only a recording is stopped"); session = S::idle; ++stops; }
                    if (step.ignored) ++ignored;
                    if (step.start) { check(session == S::idle, "only an idle loop starts"); session = S::recording; started = now; mode = *step.start; ++starts; }
                    if (step.mode) mode = *step.mode;
                }
            };
            {   // Held dictation: a stray Alt, inside the grace period or later, never makes it a command.
                Run r{{}, b};
                r.at(0, {"ctrl"}); r.at(.05, {"ctrl", "win"}); r.at(.1, {"ctrl", "win", "alt"}); r.at(.15, {"ctrl", "win"});
                r.at(1, {"ctrl", "win", "alt"}); r.at(1.1, {"ctrl", "win"}); r.at(2, {});
                check(r.starts == 1 && r.mode == "dictation", "Alt during a held dictation is ignored");
                check(r.stops == 1, "letting go after the tap threshold stops it");
            }
            {   // Alt stuck in the key state (a missed release) is the hook's business; with it
                // reconciled the plain chord is a dictation, and with it held the full chord is a command.
                Run r{{}, b};
                r.at(0, {"ctrl", "alt", "win"});
                check(r.starts == 1 && r.mode == "command", "Ctrl+Alt+Win from idle is a command");
                r.at(.1, {"ctrl", "win"}); r.at(.12, {"ctrl", "shift", "win"});
                check(r.mode == "command", "nothing turns a command into something else");
            }
            {   // A sloppy Ctrl+Win then Shift within the grace period is cleanup; Shift later is not.
                Run r{{}, b};
                r.at(0, {"ctrl", "win"}); r.at(.1, {"ctrl", "shift", "win"});
                check(r.mode == "cleanup", "Shift completing the chord in time makes it cleanup");
                Run late{{}, b};
                late.at(0, {"ctrl", "win"}); late.at(.5, {"ctrl", "shift", "win"});
                check(late.mode == "dictation", "Shift after the grace period changes nothing");
            }
            {   // Tap to start, tap again to stop; the next press starts a new recording at once,
                // while the last one is still being transcribed.
                Run r{{}, b};
                r.at(0, {"ctrl", "win"}); r.at(.2, {});
                check(r.starts == 1 && r.stops == 0, "a tap keeps recording");
                r.at(3, {"ctrl", "win"});
                check(r.stops == 1, "the next press stops it");
                r.at(3.1, {}); r.at(3.5, {"ctrl", "win"});
                check(r.starts == 2 && r.mode == "dictation", "a press right after a stop starts the next recording");
                r.at(3.6, {}); r.at(4, {"ctrl", "win"}); r.at(4.1, {}); r.at(4.5, {"ctrl", "alt", "win"});
                check(r.stops == 2 && r.starts == 3 && r.mode == "command", "and the command chord a command");
                // Holding the stopping chord does not start another one: only a fresh press does.
                Run held{{}, b};
                held.at(0, {"ctrl", "win"}); held.at(.2, {}); held.at(1, {"ctrl", "win"}); held.at(1.5, {"ctrl", "win"}); held.at(2, {});
                check(held.starts == 1 && held.stops == 1, "the press that stops is not also a start");
                // Were the loop ever told a recording is finishing, the press would be reported.
                Run busy{{}, b};
                busy.session = S::busy; busy.at(0, {"ctrl", "win"});
                check(busy.starts == 0 && busy.ignored == 1, "a press that does nothing is reported, never silent");
            }
            {   // Press, then press again: the second press stops the dictation, so it is transcribed.
                // It is never a cancel, nor a cancel followed by a fresh start, also with Esc stuck in
                // the key state (a missed release) or a cancel request landing in the same tick.
                Bindings c = b; c.cancel = {"esc"};
                struct Loop {
                    ChordTracker t; const Bindings& b; S session = S::idle; int starts = 0, stops = 0, cancels = 0;
                    // One key going down (`pressed`, already in `held`), then the tick that follows,
                    // in the app's order: stop, then a cancel unless the chord acted, then start.
                    void key(double now, KeyChord held, std::optional<std::string> pressed, bool other_cancel = false) {
                        const bool cancel = (pressed && b.cancel_press(held, pressed)) || other_cancel;
                        auto step = t.tick(b, held, now, session, false, .45);
                        if (step.stop) { session = S::idle; ++stops; }
                        if (cancel_applies(cancel, step) && session == S::recording) { session = S::idle; ++cancels; }
                        if (step.start) { session = S::recording; ++starts; }
                    }
                };
                Loop plain{{}, c};
                plain.key(0, {"ctrl"}, "ctrl"); plain.key(.05, {"ctrl", "win"}, "win"); plain.key(.2, {}, {});
                plain.key(18, {"ctrl"}, "ctrl"); plain.key(18.05, {"ctrl", "win"}, "win"); plain.key(18.2, {}, {});
                check(plain.starts == 1 && plain.stops == 1 && plain.cancels == 0, "press, press again: one recording, stopped, not cancelled");
                Loop stuck{{}, c};
                stuck.key(0, {"esc", "ctrl"}, "ctrl"); stuck.key(.05, {"esc", "ctrl", "win"}, "win"); stuck.key(.2, {"esc"}, {});
                stuck.key(18, {"esc", "ctrl"}, "ctrl"); stuck.key(18.05, {"esc", "ctrl", "win"}, "win"); stuck.key(18.2, {"esc"}, {});
                check(stuck.starts == 1 && stuck.stops == 1 && stuck.cancels == 0, "an Esc still marked held never turns the stopping press into a cancel");
                check(!c.cancel_press({"esc", "ctrl"}, "ctrl") && !c.cancel_press({"esc", "ctrl", "win"}, "win"), "only the cancel key itself going down cancels");
                Loop same{{}, c};
                same.key(0, {"ctrl", "win"}, "win"); same.key(.2, {}, {});
                same.key(18, {"ctrl", "win"}, "win", true); same.key(18.2, {}, {});
                check(same.stops == 1 && same.cancels == 0 && same.starts == 1, "a cancel in the same tick as the stopping press is dropped: no cancel, no new start");
                check(!cancel_applies(true, ChordTracker::Step{"dictation"}) && !cancel_applies(false, {}) && cancel_applies(true, {}), "the chord wins a tick it acts in");
                Loop esc{{}, c};
                esc.key(0, {"ctrl", "win"}, "win"); esc.key(.2, {}, {}); esc.key(5, {"esc"}, "esc");
                check(esc.cancels == 1 && esc.stops == 0, "Esc on its own still cancels");
                check(!c.cancel_press({"ctrl", "win", "esc"}, "esc"), "Esc with a dictation chord held is part of that chord, not a cancel");
            }
            {   // A release the hook missed: the key stays marked held, so the chord is still
                // "matched" and pressing it again is no fresh press. Once Windows' key state
                // clears the stale key, the next press starts a recording.
                std::array<bool, 256> marked{}, hidden{}, down{};
                marked[0x11] = marked[0x5b] = true;   // Ctrl and Win marked held...
                hidden[0x5b] = true;                   // ...Win swallowed by the hook (Windows never saw it)
                down[0x5b] = false; down[0x11] = false; // ...and Ctrl is up as far as Windows knows.
                marked[0x10] = down[0x10] = true;      // Shift really held.
                auto stale = stale_keys(256, [&](unsigned k) { return marked[k]; }, [&](unsigned k) { return hidden[k]; }, [&](unsigned k) { return down[k]; });
                check(stale == std::vector<unsigned>{0x11}, "only the key Windows says is up and saw go down is released");
                check(stale_keys(256, [](unsigned) { return false; }, [](unsigned) { return false; }, [](unsigned) { return false; }).empty(), "nothing marked, nothing stale");
                Run r{{}, b};
                r.at(0, {"ctrl", "win"}); r.at(.2, {"ctrl", "win"}); r.at(5, {"ctrl", "win"});
                check(r.starts == 1 && r.stops == 0, "with the stale keys still marked, a second press is invisible");
                r.at(5.1, {"win"});                     // Ctrl released by the fix-up
                check(r.stops == 1, "the fix-up ends the stuck hold like a release");
                r.at(6, {"ctrl", "win"});
                check(r.starts == 2, "and the next press starts a recording again");
            }
            {   // Pressing another binding's chord during a held recording is not a second press.
                Run r{{}, b};
                r.at(0, {"ctrl", "win"}); r.at(1, {"ctrl", "alt", "win"}); r.at(1.2, {"ctrl", "win"});
                check(r.stops == 0 && r.mode == "dictation", "extending the held chord neither stops nor switches");
            }
            check(!ChordTracker::may_become("dictation", "command") && !ChordTracker::may_become("command", "dictation") &&
                  ChordTracker::may_become("dictation", "cleanup"), "only dictation and cleanup trade places");
        }
        std::cout << "Hotkey naming, matching and conflict tests passed\n";
        return 0;
    } catch (const std::exception& error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
}
