#pragma once
// A soft glow around the screen edges while LocalSTT is recording.
//
// Only our own top-level windows: four thin layered strips per monitor (top, bottom, left,
// right), click-through, never activated, not in Alt+Tab or the taskbar, and excluded from
// screen capture where Windows supports it. Nothing is injected or hooked anywhere. The
// bitmap is drawn once per show and faded in and out with the window's constant alpha; while
// it stays up nothing is redrawn. Over a fullscreen game, video or presentation it stays off.
#include "common.hpp"
#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace localstt {

struct GlowColor { std::uint8_t r = 0x2b, g = 0xd6, b = 0x7b; };
// "#2BD67B", "2bd67b" or "#2D7" (any case, surrounding spaces ignored); nothing otherwise.
std::optional<GlowColor> parse_glow_color(std::string_view text);

// The band's width in pixels: `base` at 96 DPI, scaled, at least 2.
int glow_band(unsigned dpi, double base = 14);
// Opacity at `distance` pixels in from the edge (pixel centres; the edge pixel is 0.5):
// `peak` at the edge, easing to 0 at `band`.
double glow_alpha(double distance, int band, double peak);
// One premultiplied BGRA pixel, as a 32-bit DIB wants it.
std::uint32_t glow_pixel(GlowColor color, double alpha);
// The glow of a whole monitor (width x height), drawn for the part of it at (left, top) of
// size (w, h) into `pixels` (w * h, rows top down).
void paint_glow(std::uint32_t* pixels, int left, int top, int w, int h, int width, int height, int band, GlowColor color, double peak);

struct ScreenRect { long left = 0, top = 0, right = 0, bottom = 0; };
// Which monitors get the glow: "primary", "other" (all but the primary), "all" or "cursor"
// (the one with `cursor`). Unknown values mean primary.
bool glow_on_monitor(const std::string& mode, bool primary, bool has_cursor);

// Window classes of apps people dictate into that are often run fullscreen: browsers and
// Electron apps (Chrome_WidgetWin_*), Firefox, Windows Terminal, consoles, Office, JetBrains.
bool everyday_app_class(std::wstring_view name);
// Whether the foreground looks like a fullscreen game or presentation.
// notification_state: SHQueryUserNotificationState's answer. Direct3D exclusive
// fullscreen (3) and presentation mode (4) always count. An everyday app (see above) does
// not otherwise: an editor or browser filling the screen is where dictation goes, and
// Windows reports "busy" (2) for those too. Anything else counts when Windows says busy,
// or when it covers its whole monitor and is neither the desktop or taskbar nor an
// ordinary maximized window with a title bar (with an auto-hidden taskbar those cover the
// monitor too).
bool fullscreen_foreground(int notification_state, bool shell, bool everyday_app, bool maximized_with_caption, ScreenRect window, ScreenRect monitor);

// What the edge glow shows. A recording that could not start flashes red for a second;
// a dictation glows fully; a conversation glows at half strength.
struct GlowInputs {
    bool enabled = true, conversation_enabled = true;
    bool dictating = false;              // A dictation, cleanup or command is being recorded.
    bool conversation_recording = false; // Recording, not transcribing.
    double now = 0, failure_until = 0;   // Seconds.
};
struct GlowChoice {
    bool show = false, failure = false;
    double peak = 0;
};
constexpr double glow_peak = .6, conversation_glow_peak = .3, failure_glow_peak = .8, failure_glow_seconds = 1;
GlowChoice choose_glow(const GlowInputs& in);

class Glow {
public:
    struct Request {
        bool show = false;
        double peak = .6;           // Opacity at the very edge.
        GlowColor color;
        std::string monitors = "primary"; // primary, other (all but the primary), all, cursor.
        bool hide_fullscreen = true;
    };
    Glow();
    ~Glow();
    Glow(const Glow&) = delete;
    Glow& operator=(const Glow&) = delete;
    // Call often (every tick) on the thread that owns the tray. Cheap when nothing changes;
    // never throws. After a failure it logs once and stays off.
    void update(const Request& request) noexcept;
    bool visible() const;        // Any part shown, fading included.
    int windows() const;         // Strips currently created.
    bool capture_excluded() const; // Windows accepted WDA_EXCLUDEFROMCAPTURE for all of them.
    bool failed() const;
    // What the fullscreen check sees now: the notification state, the foreground window's
    // class and rectangle, and the verdict.
    static Json foreground();
private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

}
