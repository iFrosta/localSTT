#include "glow.hpp"
#include <cmath>
#include <iostream>
#include <stdexcept>

using namespace localstt;
namespace {
void check(bool value, const std::string& description) {
    if (!value) throw std::runtime_error(description);
}
bool close_to(double a, double b, double tolerance) { return std::abs(a - b) <= tolerance; }

void colours() {
    auto c = parse_glow_color("#2BD67B");
    check(c && c->r == 0x2b && c->g == 0xd6 && c->b == 0x7b, "The default colour");
    c = parse_glow_color("  2bd67b ");
    check(c && c->g == 0xd6, "No #, lower case, spaces");
    c = parse_glow_color("#f80");
    check(c && c->r == 0xff && c->g == 0x88 && c->b == 0x00, "Three digits double up");
    for (const char* bad : {"", "#", "#12345", "#1234567", "green", "#GG0000", "#2BD 67B"}) check(!parse_glow_color(bad), std::string("Refused: ") + bad);
}

void gradient() {
    check(glow_band(96) == 14 && glow_band(144) == 21 && glow_band(192) == 28 && glow_band(120) == 18, "14 px at 96 DPI, scaled");
    check(glow_band(0) == 14 && glow_band(6) == 2, "No DPI is 96; never under 2 px");
    check(close_to(glow_alpha(0, 14, .6), .6, 1e-12) && glow_alpha(14, 14, .6) == 0 && glow_alpha(30, 14, .6) == 0, "Peak at the edge, nothing past the band");
    check(close_to(glow_alpha(7, 14, .6), .15, 1e-12), "Quadratic ease: a quarter of the peak half way in");
    double previous = 1;
    for (double d = .5; d < 14; d += 1) { const double a = glow_alpha(d, 14, 1); check(a < previous && a > 0, "Fades steadily"); previous = a; }
    check(glow_alpha(-1, 14, 1) == 0 && glow_alpha(1, 0, 1) == 0 && close_to(glow_alpha(0, 14, 2), 1, 1e-12), "Nonsense in, nothing (or at most opaque) out");
    // Premultiplied BGRA: colour times alpha, alpha on top.
    const GlowColor green{0x2b, 0xd6, 0x7b};
    check(glow_pixel(green, 1) == 0xff2bd67bu, "Opaque");
    check(glow_pixel(green, 0) == 0, "Transparent is all zero");
    const auto half = glow_pixel(green, .5);
    check((half >> 24) == 128 && ((half >> 8) & 0xff) == (0xd6 * 128 + 127) / 255 && (half & 0xff) == (0x7b * 128 + 127) / 255, "Premultiplied by alpha");
    for (double a = 0; a <= 1; a += .05) {
        const auto p = glow_pixel(green, a);
        check(((p >> 16) & 0xff) <= (p >> 24) && ((p >> 8) & 0xff) <= (p >> 24) && (p & 0xff) <= (p >> 24), "No channel above alpha");
    }
}

void painting() {
    // A 100 x 60 monitor with a 10 px band; draw the top strip and the left strip.
    const GlowColor c{255, 255, 255};
    std::vector<std::uint32_t> top(100 * 10), left(10 * 40);
    paint_glow(top.data(), 0, 0, 100, 10, 100, 60, 10, c, 1);
    paint_glow(left.data(), 0, 10, 10, 40, 100, 60, 10, c, 1);
    auto alpha = [](std::uint32_t p) { return int(p >> 24); };
    check(alpha(top[50]) > 200 && alpha(top[9 * 100 + 50]) < 10, "Strong at the edge, faint at the band's inner side");
    check(alpha(top[0]) == alpha(top[99]) && alpha(top[50]) == alpha(top[0]), "Even along the edge, corners included");
    check(alpha(left[20 * 10 + 0]) == alpha(top[50]) && alpha(left[20 * 10 + 9]) == alpha(top[9 * 100 + 50]), "The side strip matches the top one");
    // Where the strips meet, the side strip carries on from the top one (distance to the
    // nearest edge, not just its own).
    check(alpha(left[0]) == alpha(top[9 * 100 + 0]) || alpha(left[0]) >= alpha(top[9 * 100 + 5]), "Strips join without a seam");
}

void monitors() {
    check(glow_on_monitor("primary", true, false) && !glow_on_monitor("primary", false, true), "Primary only");
    check(!glow_on_monitor("other", true, true) && glow_on_monitor("other", false, false), "Everything but the primary");
    check(glow_on_monitor("all", true, false) && glow_on_monitor("all", false, false), "All");
    check(glow_on_monitor("cursor", false, true) && !glow_on_monitor("cursor", true, false), "Where the cursor is");
    check(glow_on_monitor("", true, false) && !glow_on_monitor("nonsense", false, true), "Unknown means primary");
}

void fullscreen() {
    const ScreenRect monitor{0, 0, 2560, 1440};
    check(fullscreen_foreground(3, false, false, false, {}, monitor), "Direct3D exclusive fullscreen");
    check(fullscreen_foreground(2, false, false, false, {}, monitor) && fullscreen_foreground(4, false, false, false, {}, monitor), "Busy (an unknown fullscreen app) and presentation mode");
    // A browser, editor or terminal filling the screen is where people dictate: Windows calls
    // that busy too, but the glow stays. Exclusive fullscreen and presentations still win.
    check(!fullscreen_foreground(2, false, true, false, {0, 0, 2560, 1440}, monitor), "An everyday app in fullscreen keeps the glow");
    check(fullscreen_foreground(3, false, true, false, {0, 0, 2560, 1440}, monitor) && fullscreen_foreground(4, false, true, false, {}, monitor), "Unless it is exclusive or a presentation");
    check(everyday_app_class(L"Chrome_WidgetWin_1") && everyday_app_class(L"MozillaWindowClass") && everyday_app_class(L"CASCADIA_HOSTING_WINDOW_CLASS"), "Browsers, Electron, Terminal");
    check(!everyday_app_class(L"UnityWndClass") && !everyday_app_class(L"UnrealWindow") && !everyday_app_class(L"SDL_app") && !everyday_app_class(L""), "Games are not everyday apps");
    check(!fullscreen_foreground(5, false, false, false, {100, 100, 900, 700}, monitor), "An ordinary window");
    check(fullscreen_foreground(5, false, false, false, {0, 0, 2560, 1440}, monitor), "Borderless fullscreen covers the monitor");
    check(fullscreen_foreground(5, false, false, false, {-8, -8, 2568, 1448}, monitor), "Covering with margins to spare");
    check(!fullscreen_foreground(5, false, false, false, {-8, -8, 2568, 1400}, monitor), "A maximized window leaves the taskbar");
    check(!fullscreen_foreground(5, false, false, true, {-8, -8, 2568, 1448}, monitor), "Maximized with a title bar over an auto-hidden taskbar is not fullscreen");
    check(!fullscreen_foreground(5, true, false, false, {0, 0, 2560, 1440}, monitor), "The desktop covers the monitor but is not an app");
    check(!fullscreen_foreground(5, false, false, false, {2560, 0, 5120, 1440}, monitor), "Fullscreen on another monitor is judged against that one");
    check(!fullscreen_foreground(0, false, false, false, {0, 0, 10, 10}, {}), "No monitor, no verdict");
}

void choosing() {
    GlowInputs in;
    check(!choose_glow(in).show, "Nothing recording, no glow");
    in.dictating = true;
    auto g = choose_glow(in);
    check(g.show && !g.failure && g.peak == glow_peak, "A dictation glows fully");
    in.conversation_recording = true;
    check(choose_glow(in).peak == glow_peak, "A dictation during a conversation glows fully");
    in.dictating = false;
    check(choose_glow(in).show && choose_glow(in).peak == conversation_glow_peak, "A conversation at half strength");
    in.conversation_enabled = false;
    check(!choose_glow(in).show, "Conversation glow off");
    in.now = 10;
    in.failure_until = 11;
    g = choose_glow(in);
    check(g.show && g.failure && g.peak == failure_glow_peak, "A failed start flashes");
    in.now = 11;
    check(!choose_glow(in).show, "For a second");
    in.enabled = false;
    in.dictating = true;
    in.failure_until = 20;
    check(!choose_glow(in).show, "Glow off is off");
}
}

int main() {
    try {
        colours();
        gradient();
        painting();
        monitors();
        fullscreen();
        choosing();
        std::cout << "Glow colour, gradient, monitor, fullscreen and choice tests passed\n";
        return 0;
    } catch (const std::exception& error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
}
