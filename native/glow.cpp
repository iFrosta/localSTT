#include "glow.hpp"
#include <shellapi.h>
#include <shellscalingapi.h>
#include <algorithm>
#include <cctype>
#include <cmath>
#include <stdexcept>

namespace localstt {

std::optional<GlowColor> parse_glow_color(std::string_view text) {
    while (!text.empty() && std::isspace(static_cast<unsigned char>(text.front()))) text.remove_prefix(1);
    while (!text.empty() && std::isspace(static_cast<unsigned char>(text.back()))) text.remove_suffix(1);
    if (!text.empty() && text.front() == '#') text.remove_prefix(1);
    if (text.size() != 6 && text.size() != 3) return std::nullopt;
    auto digit = [](char c) -> int {
        if (c >= '0' && c <= '9') return c - '0';
        c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
        return c >= 'a' && c <= 'f' ? c - 'a' + 10 : -1;
    };
    int v[6];
    for (size_t i = 0; i < 6; ++i) {
        const char c = text.size() == 3 ? text[i / 2] : text[i];
        if ((v[i] = digit(c)) < 0) return std::nullopt;
    }
    return GlowColor{static_cast<std::uint8_t>(v[0] * 16 + v[1]), static_cast<std::uint8_t>(v[2] * 16 + v[3]), static_cast<std::uint8_t>(v[4] * 16 + v[5])};
}

int glow_band(unsigned dpi, double base) {
    if (!dpi) dpi = 96;
    return std::max(2, static_cast<int>(std::lround(base * dpi / 96.0)));
}

double glow_alpha(double distance, int band, double peak) {
    if (band <= 0 || distance >= band || distance < 0) return 0;
    const double t = 1 - distance / band;
    return std::clamp(peak, 0.0, 1.0) * t * t;
}

std::uint32_t glow_pixel(GlowColor color, double alpha) {
    const auto a = static_cast<std::uint32_t>(std::lround(std::clamp(alpha, 0.0, 1.0) * 255));
    auto times = [a](std::uint8_t c) { return (c * a + 127) / 255; };
    return a << 24 | times(color.r) << 16 | times(color.g) << 8 | times(color.b);
}

void paint_glow(std::uint32_t* pixels, int left, int top, int w, int h, int width, int height, int band, GlowColor color, double peak) {
    for (int y = 0; y < h; ++y)
        for (int x = 0; x < w; ++x) {
            const double gx = left + x + .5, gy = top + y + .5;
            const double distance = std::min({gx, gy, width - gx, height - gy});
            pixels[static_cast<size_t>(y) * w + x] = glow_pixel(color, glow_alpha(distance, band, peak));
        }
}

bool glow_on_monitor(const std::string& mode, bool primary, bool has_cursor) {
    if (mode == "all") return true;
    if (mode == "other") return !primary;
    if (mode == "cursor") return has_cursor;
    return primary;
}

GlowChoice choose_glow(const GlowInputs& in) {
    if (!in.enabled) return {};
    if (in.now < in.failure_until) return {true, true, failure_glow_peak};
    if (in.dictating) return {true, false, glow_peak};
    if (in.conversation_recording && in.conversation_enabled) return {true, false, conversation_glow_peak};
    return {};
}

bool everyday_app_class(std::wstring_view name) {
    for (std::wstring_view prefix : {L"Chrome_WidgetWin_", L"MozillaWindowClass", L"CASCADIA_HOSTING_WINDOW_CLASS", L"ConsoleWindowClass", L"OpusApp", L"XLMAIN", L"SunAwtFrame", L"Notepad"})
        if (name.starts_with(prefix)) return true;
    return false;
}

bool fullscreen_foreground(int notification_state, bool shell, bool everyday_app, bool maximized_with_caption, ScreenRect window, ScreenRect monitor) {
    if (notification_state == 3 || notification_state == 4) return true;
    if (shell || everyday_app || maximized_with_caption) return false;
    if (notification_state == 2) return true;
    if (monitor.right <= monitor.left || monitor.bottom <= monitor.top) return false;
    return window.left <= monitor.left && window.top <= monitor.top && window.right >= monitor.right && window.bottom >= monitor.bottom;
}

namespace {
constexpr const wchar_t* glow_class = L"LocalSTT.Native.Glow";
constexpr double fade_ms = 150;
constexpr unsigned long long recheck_ms = 400;
#ifndef WDA_EXCLUDEFROMCAPTURE
constexpr DWORD WDA_EXCLUDEFROMCAPTURE = 0x11;
#endif

struct Screen { HMONITOR monitor; RECT rect; unsigned dpi; bool primary; };
std::vector<Screen> screens() {
    std::vector<Screen> out;
    EnumDisplayMonitors(nullptr, nullptr, [](HMONITOR m, HDC, LPRECT, LPARAM data) -> BOOL {
        MONITORINFO info{sizeof(info)};
        if (!GetMonitorInfoW(m, &info)) return TRUE;
        UINT x = 96, y = 96;
        if (FAILED(GetDpiForMonitor(m, MDT_EFFECTIVE_DPI, &x, &y))) x = 96;
        reinterpret_cast<std::vector<Screen>*>(data)->push_back({m, info.rcMonitor, x, (info.dwFlags & MONITORINFOF_PRIMARY) != 0});
        return TRUE;
    }, reinterpret_cast<LPARAM>(&out));
    return out;
}
// Where the glow goes, as text: changes when a monitor is added, removed, moved or rescaled,
// or (for "cursor") when the cursor moves to another monitor.
std::string layout_of(const std::vector<Screen>& list, const std::string& mode) {
    POINT cursor{};
    GetCursorPos(&cursor);
    const HMONITOR here = MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST);
    std::string s;
    for (const auto& m : list)
        if (glow_on_monitor(mode, m.primary, m.monitor == here))
            s += std::to_string(m.rect.left) + "," + std::to_string(m.rect.top) + "," + std::to_string(m.rect.right) + "," + std::to_string(m.rect.bottom) + "@" + std::to_string(m.dpi) + ";";
    return s;
}
bool same(const GlowColor& a, const GlowColor& b) { return a.r == b.r && a.g == b.g && a.b == b.b; }
}

struct Glow::Impl {
    struct Strip { HWND window = nullptr; RECT rect{}; HDC dc = nullptr; HBITMAP bitmap = nullptr; HGDIOBJ previous = nullptr; };
    std::vector<Strip> strips;
    double alpha = 0;
    bool shown = false, failed = false, excluded = false, dirty = false, fullscreen = false, built_any = false;
    unsigned long long last = 0, last_check = 0;
    Request built;
    std::string layout;

    static LRESULT CALLBACK procedure(HWND window, UINT message, WPARAM wp, LPARAM lp) {
        switch (message) {
        case WM_NCHITTEST: return HTTRANSPARENT;
        case WM_MOUSEACTIVATE: return MA_NOACTIVATE;
        case WM_DISPLAYCHANGE: case WM_DPICHANGED: case WM_SETTINGCHANGE:
            if (auto self = reinterpret_cast<Impl*>(GetWindowLongPtrW(window, GWLP_USERDATA))) self->dirty = true;
            return message == WM_DPICHANGED ? 0 : DefWindowProcW(window, message, wp, lp);
        }
        return DefWindowProcW(window, message, wp, lp);
    }
    static void register_class() {
        static bool done = false;
        if (done) return;
        WNDCLASSEXW wc{sizeof(wc)};
        wc.lpfnWndProc = procedure;
        wc.hInstance = GetModuleHandleW(nullptr);
        wc.lpszClassName = glow_class;
        if (!RegisterClassExW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) throw std::runtime_error("cannot register the glow window class");
        done = true;
    }
    void destroy() {
        for (auto& s : strips) {
            if (s.window) DestroyWindow(s.window);
            if (s.dc) { SelectObject(s.dc, s.previous); DeleteDC(s.dc); }
            if (s.bitmap) DeleteObject(s.bitmap);
        }
        strips.clear();
        shown = false;
        built_any = false;
    }
    void add(const RECT& monitor, RECT part, int band, const Request& r) {
        const int w = part.right - part.left, h = part.bottom - part.top;
        if (w <= 0 || h <= 0) return;
        Strip s;
        s.rect = part;
        BITMAPINFO info{};
        info.bmiHeader.biSize = sizeof(info.bmiHeader);
        info.bmiHeader.biWidth = w;
        info.bmiHeader.biHeight = -h;
        info.bmiHeader.biPlanes = 1;
        info.bmiHeader.biBitCount = 32;
        info.bmiHeader.biCompression = BI_RGB;
        void* bits = nullptr;
        s.bitmap = CreateDIBSection(nullptr, &info, DIB_RGB_COLORS, &bits, nullptr, 0);
        if (!s.bitmap || !bits) throw std::runtime_error("cannot create the glow bitmap");
        paint_glow(static_cast<std::uint32_t*>(bits), part.left - monitor.left, part.top - monitor.top, w, h, monitor.right - monitor.left, monitor.bottom - monitor.top, band, r.color, r.peak);
        s.dc = CreateCompatibleDC(nullptr);
        if (!s.dc) { DeleteObject(s.bitmap); throw std::runtime_error("cannot create the glow drawing context"); }
        s.previous = SelectObject(s.dc, s.bitmap);
        s.window = CreateWindowExW(WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST, glow_class, L"", WS_POPUP,
                                   part.left, part.top, w, h, nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
        if (!s.window) {
            SelectObject(s.dc, s.previous); DeleteDC(s.dc); DeleteObject(s.bitmap);
            throw std::runtime_error("cannot create the glow window; Win32 error " + std::to_string(GetLastError()));
        }
        SetWindowLongPtrW(s.window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(this));
        // Not in screenshots, screen sharing or recordings. Older Windows refuses; the glow
        // still shows there.
        if (!SetWindowDisplayAffinity(s.window, WDA_EXCLUDEFROMCAPTURE)) excluded = false;
        strips.push_back(s);
    }
    void build(const Request& r, const std::vector<Screen>& all) {
        destroy();
        register_class();
        excluded = true;
        POINT cursor{};
        GetCursorPos(&cursor);
        const HMONITOR here = MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST);
        for (const auto& m : all) {
            if (!glow_on_monitor(r.monitors, m.primary, m.monitor == here)) continue;
            const RECT& a = m.rect;
            const int band = std::min({glow_band(m.dpi), static_cast<int>((a.right - a.left) / 2), static_cast<int>((a.bottom - a.top) / 2)});
            if (band <= 0) continue;
            add(a, {a.left, a.top, a.right, a.top + band}, band, r);
            add(a, {a.left, a.bottom - band, a.right, a.bottom}, band, r);
            add(a, {a.left, a.top + band, a.left + band, a.bottom - band}, band, r);
            add(a, {a.right - band, a.top + band, a.right, a.bottom - band}, band, r);
        }
        built = r;
        built_any = true;
        layout = layout_of(all, r.monitors);
        dirty = false;
    }
    void present() {
        BLENDFUNCTION blend{AC_SRC_OVER, 0, static_cast<BYTE>(std::lround(std::clamp(alpha, 0.0, 1.0) * 255)), AC_SRC_ALPHA};
        for (auto& s : strips) {
            POINT position{s.rect.left, s.rect.top}, origin{0, 0};
            SIZE size{s.rect.right - s.rect.left, s.rect.bottom - s.rect.top};
            UpdateLayeredWindow(s.window, nullptr, &position, &size, s.dc, &origin, 0, &blend, ULW_ALPHA);
            if (!shown) SetWindowPos(s.window, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW | SWP_NOOWNERZORDER);
        }
        shown = true;
    }
    static bool foreground_fullscreen(Json* report = nullptr) {
        QUERY_USER_NOTIFICATION_STATE state{};
        if (FAILED(SHQueryUserNotificationState(&state))) state = QUERY_USER_NOTIFICATION_STATE(0);
        const HWND fg = GetForegroundWindow();
        bool shell = !fg || fg == GetShellWindow() || fg == GetDesktopWindow();
        if (!shell) {
            DWORD process = 0;
            GetWindowThreadProcessId(fg, &process);
            wchar_t own[64]{};
            GetClassNameW(fg, own, 64);
            shell = process == GetCurrentProcessId() || !wcscmp(own, L"Progman") || !wcscmp(own, L"WorkerW") || !wcscmp(own, L"Shell_TrayWnd") || !wcscmp(own, L"Shell_SecondaryTrayWnd");
        }
        RECT window{};
        MONITORINFO info{sizeof(info)};
        if (!shell && (!GetWindowRect(fg, &window) || !GetMonitorInfoW(MonitorFromWindow(fg, MONITOR_DEFAULTTONEAREST), &info))) shell = true;
        const bool captioned = !shell && IsZoomed(fg) && (GetWindowLongW(fg, GWL_STYLE) & WS_CAPTION) == WS_CAPTION;
        wchar_t name[64]{};
        if (fg) GetClassNameW(fg, name, 64);
        const bool everyday = everyday_app_class(name);
        if (report) {
            *report = {{"notification_state", static_cast<int>(state)}, {"class", utf8(name)}, {"shell", shell}, {"everyday_app", everyday}, {"maximized_with_caption", captioned},
                       {"window", {window.left, window.top, window.right, window.bottom}}, {"monitor", {info.rcMonitor.left, info.rcMonitor.top, info.rcMonitor.right, info.rcMonitor.bottom}}};
        }
        return fullscreen_foreground(static_cast<int>(state), shell, everyday, captioned, {window.left, window.top, window.right, window.bottom},
                                     {info.rcMonitor.left, info.rcMonitor.top, info.rcMonitor.right, info.rcMonitor.bottom});
    }
    void update(const Request& r) {
        const auto now = GetTickCount64();
        const double elapsed = last ? std::min(100.0, static_cast<double>(now - last)) : 25.0;
        last = now;
        bool want = r.show;
        const bool due = now - last_check >= recheck_ms;
        if (want && (due || !built_any)) {
            last_check = now;
            fullscreen = r.hide_fullscreen && foreground_fullscreen();
        }
        if (want && fullscreen) want = false;
        if (want) {
            const bool changed = !same(r.color, built.color) || r.peak != built.peak || r.monitors != built.monitors;
            if (!built_any || changed || dirty) build(r, screens());
            else if (due) {
                const auto all = screens();
                if (layout_of(all, r.monitors) != layout) build(r, all);
            }
        }
        const double target = want ? 1 : 0, before = alpha;
        if (alpha < target) alpha = std::min(target, alpha + elapsed / fade_ms);
        else if (alpha > target) alpha = std::max(target, alpha - elapsed / fade_ms);
        if (strips.empty()) {
            // Nothing to draw on (no matching monitor): remember the fade anyway, so a change
            // of monitors mid-recording shows it.
            if (alpha == 0) built_any = built_any && want;
            return;
        }
        if (alpha != before || !shown) {
            if (alpha > 0) present();
            else destroy();
        }
    }
};

Glow::Glow() : impl_(std::make_unique<Impl>()) {}
Glow::~Glow() { impl_->destroy(); }
void Glow::update(const Request& request) noexcept {
    if (impl_->failed) return;
    try { impl_->update(request); }
    catch (const std::exception& e) {
        impl_->failed = true;
        impl_->destroy();
        try { log(std::string("Recording glow is off for this session: ") + e.what()); } catch (...) {}
    } catch (...) {
        impl_->failed = true;
        impl_->destroy();
    }
}
bool Glow::visible() const { return impl_->shown && !impl_->strips.empty(); }
int Glow::windows() const { return static_cast<int>(impl_->strips.size()); }
bool Glow::capture_excluded() const { return impl_->excluded && !impl_->strips.empty(); }
bool Glow::failed() const { return impl_->failed; }
Json Glow::foreground() {
    Json report;
    const bool full = Impl::foreground_fullscreen(&report);
    report["fullscreen"] = full;
    return report;
}

}
