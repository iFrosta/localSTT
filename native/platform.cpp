#include "platform.hpp"
#include <mmsystem.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <ole2.h>
#include <shobjidl.h>
#include <wrl/client.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstring>
#include <cstdint>
#include <future>
#include <optional>
#include <sstream>
#include <stdexcept>
#include <thread>

namespace localstt {
namespace {
using Microsoft::WRL::ComPtr;
constexpr std::size_t sample_rate = 16000;
constexpr std::size_t maximum_samples = sample_rate * 60 * 60 * 4; // Four hours.

void check_hr(HRESULT hr, const char* operation) {
    if (FAILED(hr)) {
        std::ostringstream message;
        message << operation << " failed (HRESULT 0x" << std::hex << static_cast<unsigned long>(hr) << ")";
        throw std::runtime_error(message.str());
    }
}
void check_wave(MMRESULT result, const char* operation) {
    if (result != MMSYSERR_NOERROR) {
        wchar_t description[MAXERRORLENGTH]{};
        waveInGetErrorTextW(result, description, MAXERRORLENGTH);
        throw std::runtime_error(std::string(operation) + ": " + utf8(description));
    }
}
struct ComApartment {
    HRESULT result = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    ComApartment() {
        if (FAILED(result) && result != RPC_E_CHANGED_MODE) check_hr(result, "CoInitializeEx");
    }
    ~ComApartment() { if (SUCCEEDED(result)) CoUninitialize(); }
};
struct MediaFoundation {
    MediaFoundation() { check_hr(MFStartup(MF_VERSION, MFSTARTUP_FULL), "MFStartup"); }
    ~MediaFoundation() { MFShutdown(); }
};
struct OleApartment {
    HRESULT result = OleInitialize(nullptr);
    ~OleApartment() { if (SUCCEEDED(result)) OleUninitialize(); }
};
struct ClipboardLock {
    bool opened = false;
    explicit ClipboardLock(HWND owner) {
        for (int attempt = 0; attempt < 10; ++attempt) {
            if (OpenClipboard(owner)) { opened = true; break; }
            Sleep(20);
        }
    }
    ~ClipboardLock() { if (opened) CloseClipboard(); }
};
struct ClipboardOwner {
    HWND window = CreateWindowExW(0, L"STATIC", L"LocalSTT Clipboard", 0, 0, 0, 0, 0,
                                  HWND_MESSAGE, nullptr, GetModuleHandleW(nullptr), nullptr);
    ~ClipboardOwner() { if (window) DestroyWindow(window); }
};
void delay(double seconds) {
    if (std::isfinite(seconds) && seconds > 0)
        std::this_thread::sleep_for(std::chrono::duration<double>(std::min(seconds, 30.0)));
}
INPUT key(WORD vk, WORD scan, DWORD flags) {
    INPUT input{};
    input.type = INPUT_KEYBOARD;
    input.ki.wVk = vk;
    input.ki.wScan = scan;
    input.ki.dwFlags = flags;
    input.ki.dwExtraInfo = input_marker;
    return input;
}
}

Target capture_target() {
    Target result;
    result.window = GetForegroundWindow();
    if (result.window) {
        GUITHREADINFO info{sizeof(info)};
        if (GetGUIThreadInfo(GetWindowThreadProcessId(result.window, nullptr), &info))
            result.control = info.hwndFocus;
    }
    return result;
}

bool target_matches(Target target) {
    if (!target.window || !IsWindow(target.window)) return false;
    const auto current = capture_target();
    return current.window == target.window && (!target.control || current.control == target.control);
}

bool modifiers_down() {
    for (int key_code : {VK_CONTROL, VK_SHIFT, VK_MENU, VK_LWIN, VK_RWIN})
        if (GetAsyncKeyState(key_code) & 0x8000) return true;
    return false;
}

std::size_t type_text(Target target, std::wstring_view text, double interval_seconds, std::size_t burst) {
    // One SendInput call per burst: the per-character sleep used to cap typing at the
    // system timer rate (about 64 characters a second), whatever the interval said.
    burst = std::max<std::size_t>(1, burst);
    std::size_t sent = 0;
    std::vector<INPUT> inputs;
    inputs.reserve((burst + 1) * 2);
    while (sent < text.size()) {
        if (!target_matches(target) || modifiers_down()) break;
        std::size_t units = std::min(burst, text.size() - sent);
        // Keep a surrogate pair inside one call, never split it on focus loss.
        const wchar_t last = text[sent + units - 1];
        if (last >= 0xd800 && last <= 0xdbff && sent + units < text.size()) ++units;
        inputs.clear();
        for (std::size_t i = 0; i < units; ++i) {
            inputs.push_back(key(0, text[sent + i], KEYEVENTF_UNICODE));
            inputs.push_back(key(0, text[sent + i], KEYEVENTF_UNICODE | KEYEVENTF_KEYUP));
        }
        const UINT count = static_cast<UINT>(inputs.size());
        const UINT accepted = SendInput(count, inputs.data(), sizeof(INPUT));
        if (accepted != count) {
            // A partial insertion must not leave the Unicode key held down.
            if (accepted % 2) {
                INPUT release = inputs[accepted];
                SendInput(1, &release, sizeof(INPUT));
            }
            // Count key-downs which may already have inserted characters, preventing duplicates.
            sent += (accepted + 1) / 2;
            break;
        }
        sent += units;
        if (sent < text.size()) delay(interval_seconds);
    }
    return sent;
}

bool clipboard_text(std::wstring_view text) {
    ClipboardOwner owner;
    if (!owner.window) return false;
    const SIZE_T bytes = (text.size() + 1) * sizeof(wchar_t);
    HGLOBAL memory = GlobalAlloc(GMEM_MOVEABLE, bytes);
    if (!memory) return false;
    auto destination = static_cast<wchar_t*>(GlobalLock(memory));
    if (!destination) { GlobalFree(memory); return false; }
    std::memcpy(destination, text.data(), text.size() * sizeof(wchar_t));
    destination[text.size()] = 0;
    GlobalUnlock(memory);
    ClipboardLock lock(owner.window);
    if (!lock.opened || !EmptyClipboard() || !SetClipboardData(CF_UNICODETEXT, memory)) {
        GlobalFree(memory);
        return false;
    }
    // Ownership of memory transfers to Windows.
    return true;
}

bool paste_text(Target target, std::wstring_view text, bool restore, double delay_seconds) {
    if (!target_matches(target) || modifiers_down()) return false;
    OleApartment apartment;
    ComPtr<IDataObject> previous;
    // Preserve all clipboard formats using OLE, not just text. If preservation is
    // impossible, leave the user's clipboard untouched and let the caller retry.
    if (restore && (FAILED(apartment.result) || FAILED(OleGetClipboard(&previous)))) return false;
    if (!clipboard_text(text)) return false;
    const DWORD sequence = GetClipboardSequenceNumber();
    bool sent = false;
    if (target_matches(target) && !modifiers_down()) {
        INPUT inputs[] = {key(VK_CONTROL, 0, 0), key('V', 0, 0),
                          key('V', 0, KEYEVENTF_KEYUP), key(VK_CONTROL, 0, KEYEVENTF_KEYUP)};
        sent = SendInput(4, inputs, sizeof(INPUT)) == 4;
        if (!sent) {
            INPUT release[] = {key('V', 0, KEYEVENTF_KEYUP), key(VK_CONTROL, 0, KEYEVENTF_KEYUP)};
            SendInput(2, release, sizeof(INPUT));
        }
    }
    if (restore) {
        if (sent) delay(delay_seconds);
        // Do not overwrite text the user copied while waiting for the paste.
        if (sequence == GetClipboardSequenceNumber()) {
            if (SUCCEEDED(OleSetClipboard(previous.Get()))) OleFlushClipboard();
            else log("Could not restore the previous clipboard after paste");
        }
    }
    return sent;
}

bool apply_shell_identity(const fs::path& icon) {
    // Registered first: the name has to resolve by the time the first balloon is sent.
    bool registered = false;
    HKEY key = nullptr;
    const std::wstring path = std::wstring(L"Software\\Classes\\AppUserModelId\\") + app_user_model_id;
    if (RegCreateKeyExW(HKEY_CURRENT_USER, path.c_str(), 0, nullptr, 0, KEY_SET_VALUE, nullptr, &key, nullptr) == ERROR_SUCCESS) {
        const auto set = [&](const wchar_t* name, const std::wstring& value) {
            return RegSetValueExW(key, name, 0, REG_SZ, reinterpret_cast<const BYTE*>(value.c_str()),
                                  static_cast<DWORD>((value.size() + 1) * sizeof(wchar_t))) == ERROR_SUCCESS;
        };
        registered = set(L"DisplayName", L"LocalSTT");
        std::error_code ec;
        if (!icon.empty() && fs::exists(icon, ec)) set(L"IconUri", icon.wstring());
        RegCloseKey(key);
    }
    const bool claimed = SUCCEEDED(SetCurrentProcessExplicitAppUserModelID(app_user_model_id));
    if (!registered || !claimed) log("Notification identity was not fully applied");
    return registered && claimed;
}

struct Recorder::Impl {
    mutable std::mutex samples_mutex;
    std::mutex lifecycle_mutex;
    std::vector<float> samples;
    std::string error;
    double normalize_peak = 0.35, max_gain = 25.0;
    HWAVEIN input = nullptr;
    HANDLE event = nullptr;
    std::atomic<bool> stopping{false};
    std::thread worker;
    static constexpr std::size_t block_frames = 1600;
    std::array<std::array<std::int16_t, block_frames>, 4> buffers{};
    std::array<WAVEHDR, 4> headers{};
    std::size_t next_header = 0;

    void harvest(bool requeue) {
        // Events can coalesce across the ring's wraparound. Consume in queue
        // order (3,0,1...), never array order, or recorded speech is reordered.
        for (std::size_t processed = 0; processed < headers.size(); ++processed) {
            auto& header = headers[next_header];
            if (!(header.dwFlags & WHDR_DONE)) break;
            const std::size_t frames = header.dwBytesRecorded / sizeof(std::int16_t);
            if (frames) {
                std::lock_guard lock(samples_mutex);
                if (samples.size() + frames > maximum_samples)
                    throw std::runtime_error("Recording exceeded four hours; stop and start a new recording");
                const auto* data = reinterpret_cast<const std::int16_t*>(header.lpData);
                for (std::size_t i = 0; i < frames; ++i) samples.push_back(data[i] / 32768.0f);
            }
            header.dwBytesRecorded = 0;
            if (requeue) check_wave(waveInAddBuffer(input, &header, sizeof(header)), "waveInAddBuffer");
            next_header = (next_header + 1) % headers.size();
        }
    }
    void run() noexcept {
        try {
            while (!stopping.load()) {
                const DWORD wait = WaitForSingleObject(event, 1000);
                if (wait == WAIT_FAILED) throw std::runtime_error("Microphone event wait failed");
                if (!stopping.load()) harvest(true);
            }
            check_wave(waveInStop(input), "waveInStop");
            check_wave(waveInReset(input), "waveInReset");
            harvest(false); // Include partial buffers recorded before Stop.
        } catch (const std::exception& e) {
            waveInReset(input);
            std::lock_guard lock(samples_mutex);
            error = e.what();
        }
    }
    void cleanup() noexcept {
        if (input) {
            waveInReset(input);
            for (auto& header : headers)
                if (header.dwFlags & WHDR_PREPARED) waveInUnprepareHeader(input, &header, sizeof(header));
            waveInClose(input);
            input = nullptr;
        }
        if (event) { CloseHandle(event); event = nullptr; }
    }
};

Recorder::Recorder() : impl_(std::make_unique<Impl>()) {}
Recorder::~Recorder() { stop(); }

void Recorder::start(const Json& config) {
    std::lock_guard lifecycle(impl_->lifecycle_mutex);
    if (impl_->input) return;
    {
        std::lock_guard lock(impl_->samples_mutex);
        impl_->samples.clear();
        impl_->error.clear();
        impl_->normalize_peak = std::clamp(config.value("input_normalize_peak", 0.35), 0.0, 1.0);
        impl_->max_gain = std::clamp(config.value("input_max_gain", 25.0), 1.0, 1000.0);
    }
    impl_->stopping = false;
    impl_->next_header = 0;
    UINT device = WAVE_MAPPER;
    // Sounddevice indexes cannot be mapped reliably to Windows waveIn indexes.
    // Existing `microphone` is intentionally ignored; native_microphone starts at default.
    const auto selected = config.find("native_microphone");
    if (selected != config.end() && !selected->is_null()) {
        if (!selected->is_number_integer()) throw std::runtime_error("native_microphone must be an integer or null");
        const int index = selected->get<int>();
        if (index < 0 || static_cast<UINT>(index) >= waveInGetNumDevs())
            throw std::runtime_error("Selected native microphone is unavailable; select another input in Settings");
        device = static_cast<UINT>(index);
    }
    try {
        impl_->event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
        if (!impl_->event) throw std::runtime_error("Cannot create microphone event");
        WAVEFORMATEX format{};
        format.wFormatTag = WAVE_FORMAT_PCM;
        format.nChannels = 1;
        format.nSamplesPerSec = static_cast<DWORD>(sample_rate);
        format.wBitsPerSample = 16;
        format.nBlockAlign = 2;
        format.nAvgBytesPerSec = format.nSamplesPerSec * format.nBlockAlign;
        check_wave(waveInOpen(&impl_->input, device, &format, reinterpret_cast<DWORD_PTR>(impl_->event),
                             0, CALLBACK_EVENT), "Open microphone");
        for (std::size_t i = 0; i < impl_->headers.size(); ++i) {
            auto& header = impl_->headers[i];
            header = {};
            header.lpData = reinterpret_cast<LPSTR>(impl_->buffers[i].data());
            header.dwBufferLength = static_cast<DWORD>(impl_->buffers[i].size() * sizeof(std::int16_t));
            check_wave(waveInPrepareHeader(impl_->input, &header, sizeof(header)), "waveInPrepareHeader");
            check_wave(waveInAddBuffer(impl_->input, &header, sizeof(header)), "waveInAddBuffer");
        }
        check_wave(waveInStart(impl_->input), "Start microphone");
        impl_->worker = std::thread([this] { impl_->run(); });
    } catch (...) { impl_->cleanup(); throw; }
}

void Recorder::stop() {
    std::lock_guard lifecycle(impl_->lifecycle_mutex);
    if (!impl_->input) return;
    impl_->stopping = true;
    SetEvent(impl_->event);
    if (impl_->worker.joinable()) impl_->worker.join();
    impl_->cleanup();
}

double Recorder::duration() const {
    std::lock_guard lock(impl_->samples_mutex);
    if (!impl_->error.empty()) throw std::runtime_error(impl_->error);
    return static_cast<double>(impl_->samples.size()) / sample_rate;
}

std::vector<float> Recorder::snapshot(double offset, double max_seconds) const {
    if (!std::isfinite(offset) || !std::isfinite(max_seconds)) throw std::runtime_error("Invalid audio time range");
    std::lock_guard lock(impl_->samples_mutex);
    if (!impl_->error.empty()) throw std::runtime_error(impl_->error);
    const auto start = static_cast<std::size_t>(std::min(std::max(0.0, offset) * sample_rate,
                                                       static_cast<double>(impl_->samples.size())));
    std::size_t end = impl_->samples.size();
    if (max_seconds > 0)
        end = start + static_cast<std::size_t>(std::min(max_seconds * sample_rate, static_cast<double>(end - start)));
    std::vector<float> result(impl_->samples.begin() + start, impl_->samples.begin() + end);
    float peak = 0;
    for (float value : result) peak = std::max(peak, std::abs(value));
    const double gain = peak > 1e-5f && peak < impl_->normalize_peak
        ? std::min(impl_->normalize_peak / peak, impl_->max_gain) : 1.0;
    for (float& value : result) value = static_cast<float>(std::clamp(value * gain, -1.0, 1.0));
    return result;
}

double tail_silence(const float* samples, std::size_t count, double threshold, double max_seconds) {
    if (!std::isfinite(threshold) || !std::isfinite(max_seconds) || max_seconds <= 0) return 0;
    constexpr std::size_t window = sample_rate / 20; // 50 ms RMS, matching the Python implementation.
    const auto limit = static_cast<std::size_t>(std::min(max_seconds * sample_rate, static_cast<double>(count)));
    std::size_t silent = 0;
    while (silent + window <= limit) {
        double energy = 0;
        const auto end = count - silent;
        for (std::size_t i = end - window; i < end; ++i) energy += samples[i] * samples[i];
        if (std::sqrt(energy / window) >= threshold) break;
        silent += window;
    }
    return static_cast<double>(silent) / sample_rate;
}

double Recorder::tail_silence(double threshold, double max_seconds) const {
    std::lock_guard lock(impl_->samples_mutex);
    if (!impl_->error.empty()) throw std::runtime_error(impl_->error);
    return localstt::tail_silence(impl_->samples.data(), impl_->samples.size(), threshold, max_seconds);
}

Json Recorder::devices() {
    Json result = Json::array();
    for (UINT i = 0; i < waveInGetNumDevs(); ++i) {
        WAVEINCAPSW caps{};
        if (waveInGetDevCapsW(i, &caps, sizeof(caps)) != MMSYSERR_NOERROR) continue;
        std::wstring name = caps.szPname;
        for (auto& ch : name) if (ch == L'\n' || ch == L'\r' || ch == L'\t') ch = L' ';
        result.push_back({{"index", i}, {"name", utf8(name)}, {"default_samplerate", sample_rate}, {"api", "waveIn"}});
    }
    return result;
}

namespace {
#ifndef DRV_QUERYFUNCTIONINSTANCEID
#define DRV_QUERYFUNCTIONINSTANCEID (DRV_RESERVED + 17)
#define DRV_QUERYFUNCTIONINSTANCEIDSIZE (DRV_RESERVED + 18)
#endif
// PKEY_Device_FriendlyName, spelled out so no GUID library is needed.
const PROPERTYKEY device_friendly_name = {{0xa45c254e, 0xdf1c, 0x4efd, {0x80, 0x20, 0x67, 0xd1, 0x46, 0xa8, 0x50, 0xe0}}, 14};
// The audio endpoint behind a waveIn device ID: the microphone dictation records from,
// opened through WASAPI so both sources of a conversation share one clock.
std::wstring wave_in_endpoint(UINT id) {
    const auto device = reinterpret_cast<HWAVEIN>(static_cast<UINT_PTR>(id));
    ULONG bytes = 0;
    if (waveInMessage(device, DRV_QUERYFUNCTIONINSTANCEIDSIZE, reinterpret_cast<DWORD_PTR>(&bytes), 0) != MMSYSERR_NOERROR || bytes < sizeof(wchar_t))
        throw std::runtime_error("Cannot find the selected microphone's audio endpoint");
    std::wstring text(bytes / sizeof(wchar_t), L'\0');
    if (waveInMessage(device, DRV_QUERYFUNCTIONINSTANCEID, reinterpret_cast<DWORD_PTR>(text.data()), bytes) != MMSYSERR_NOERROR)
        throw std::runtime_error("Cannot find the selected microphone's audio endpoint");
    text.resize(wcsnlen(text.c_str(), text.size()));
    return text;
}
// QueryPerformanceCounter in 100 ns units, the clock WASAPI stamps packets with.
long long qpc_100ns() {
    static const long long frequency = [] { LARGE_INTEGER f{}; QueryPerformanceFrequency(&f); return f.QuadPart; }();
    LARGE_INTEGER counter{};
    QueryPerformanceCounter(&counter);
    return counter.QuadPart / frequency * 10000000 + counter.QuadPart % frequency * 10000000 / frequency;
}
const char* sample_type_name(SampleType type) {
    switch (type) {
    case SampleType::float32: return "float32";
    case SampleType::pcm16: return "pcm16";
    case SampleType::pcm24: return "pcm24";
    case SampleType::pcm32: return "pcm32";
    }
    return "?";
}
}

struct ConversationRecorder::Impl {
    struct Source {
        const char* name = "";
        bool loopback = false;
        std::optional<UINT> wave_id; // Microphone only; none follows the Windows default.
        ComPtr<IAudioClient> client;
        ComPtr<IAudioCaptureClient> capture;
        std::wstring device_id, device_name;
        StreamFormat format;
        std::unique_ptr<Resampler> resampler;
        StreamAligner aligner;
        std::vector<float> mono, resampled;
        double retry_at = 0;
        std::string error;
        unsigned long long packets = 0, captured = 0, silence = 0, dropped = 0, untimed = 0;
        double lead = 0; // Seconds the latest timestamp was ahead of the clock.
        int opens = 0;
        float peak = 0;
        bool follows_default() const { return loopback || !wave_id; }
    };
    Source sources[2]; // 0: microphone, 1: computer sound.
    ConversationTracks mix; // Interleaved microphone, computer sound.
    WavWriter wav;
    std::thread worker;
    std::atomic<bool> stopping{false}, active{false};
    std::atomic<long long> stopped_at{0};
    long long started = 0;
    mutable std::mutex mutex;
    std::string error, warning;
    Json published = Json::object();
    std::mutex lifecycle;

    double now() const { return static_cast<double>(qpc_100ns() - started) / 1e7; }
    void close(Source& s) {
        if (s.client) s.client->Stop();
        s.capture.Reset();
        s.client.Reset();
    }
    ComPtr<IMMDevice> endpoint(IMMDeviceEnumerator* devices, const Source& s) {
        ComPtr<IMMDevice> device;
        if (s.loopback) check_hr(devices->GetDefaultAudioEndpoint(eRender, eConsole, &device), "Find the default output device");
        else if (!s.wave_id) check_hr(devices->GetDefaultAudioEndpoint(eCapture, eConsole, &device), "Find the default microphone");
        else check_hr(devices->GetDevice(wave_in_endpoint(*s.wave_id).c_str(), &device), "Find the selected microphone");
        return device;
    }
    static std::wstring id_of(IMMDevice* device) {
        LPWSTR id = nullptr;
        check_hr(device->GetId(&id), "Read the audio device ID");
        std::wstring result = id;
        CoTaskMemFree(id);
        return result;
    }
    void open(IMMDeviceEnumerator* devices, Source& s) {
        close(s);
        auto device = endpoint(devices, s);
        s.device_id = id_of(device.Get());
        s.device_name.clear();
        ComPtr<IPropertyStore> properties;
        if (SUCCEEDED(device->OpenPropertyStore(STGM_READ, &properties))) {
            PROPVARIANT name;
            PropVariantInit(&name);
            if (SUCCEEDED(properties->GetValue(device_friendly_name, &name)) && name.vt == VT_LPWSTR) s.device_name = name.pwszVal;
            PropVariantClear(&name);
        }
        ComPtr<IAudioClient> client;
        check_hr(device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, &client), s.loopback ? "Open the output device" : "Open the microphone");
        WAVEFORMATEX* raw = nullptr;
        check_hr(client->GetMixFormat(&raw), "Read the device format");
        std::unique_ptr<WAVEFORMATEX, decltype(&CoTaskMemFree)> format(raw, &CoTaskMemFree);
        s.format = stream_format(*format);
        // 200 ms of buffer; it is drained every 10 ms.
        check_hr(client->Initialize(AUDCLNT_SHAREMODE_SHARED, s.loopback ? AUDCLNT_STREAMFLAGS_LOOPBACK : 0, 2000000, 0, format.get(), nullptr),
                 s.loopback ? "Capture the computer's sound" : "Capture the microphone");
        ComPtr<IAudioCaptureClient> capture;
        check_hr(client->GetService(IID_PPV_ARGS(&capture)), "Open the capture stream");
        check_hr(client->Start(), "Start capturing");
        s.client = client;
        s.capture = capture;
        s.resampler = std::make_unique<Resampler>(s.format.rate, conversation_rate);
        s.error.clear();
        ++s.opens;
        log(std::string("conversation: ") + s.name + " from " + (s.device_name.empty() ? utf8(s.device_id) : utf8(s.device_name)) + ", " +
            std::to_string(s.format.rate) + " Hz, " + std::to_string(s.format.channels) + " ch, " + sample_type_name(s.format.type));
    }
    bool try_open(IMMDeviceEnumerator* devices, Source& s, double at) {
        try { open(devices, s); return true; }
        catch (const std::exception& e) {
            close(s);
            if (s.error != e.what()) log(std::string("conversation: ") + s.name + " unavailable: " + e.what());
            s.error = e.what();
            s.retry_at = at + 2;
            return false;
        }
    }
    void deliver(int index, const float* samples, std::size_t count, double at) {
        auto& s = sources[index];
        const auto plan = s.aligner.packet(count, at);
        mix.silence(index, plan.silence);
        if (plan.drop < count) mix.push(index, samples + plan.drop, count - plan.drop);
        s.silence += plan.silence;
        s.dropped += plan.drop;
        for (std::size_t i = plan.drop; i < count; ++i) s.peak = std::max(s.peak, std::abs(samples[i]));
    }
    void drain(int index, double current) {
        auto& s = sources[index];
        if (!s.capture) return;
        for (;;) {
            UINT32 next = 0;
            HRESULT hr = s.capture->GetNextPacketSize(&next);
            if (SUCCEEDED(hr) && !next) return;
            BYTE* data = nullptr;
            UINT32 frames = 0;
            DWORD flags = 0;
            UINT64 position = 0, stamp = 0;
            if (SUCCEEDED(hr)) hr = s.capture->GetBuffer(&data, &frames, &flags, &position, &stamp);
            if (FAILED(hr)) {
                // Unplugged, disabled, or taken over in exclusive mode: try again shortly.
                std::ostringstream text;
                text << "capture stopped (HRESULT 0x" << std::hex << static_cast<unsigned long>(hr) << ")";
                log(std::string("conversation: ") + s.name + " " + text.str());
                s.error = text.str();
                close(s);
                s.retry_at = current + 1;
                return;
            }
            s.mono.clear();
            if (flags & AUDCLNT_BUFFERFLAGS_SILENT) s.mono.assign(frames, 0.f);
            else to_mono(data, frames, s.format, s.mono);
            s.capture->ReleaseBuffer(frames);
            double at = (flags & AUDCLNT_BUFFERFLAGS_TIMESTAMP_ERROR) || !stamp ? NAN : static_cast<double>(static_cast<long long>(stamp) - started) / 1e7;
            // A timestamp seconds away from now is a driver's mistake, not a gap.
            // Loopback packets carry the time they are played, ahead of now by the output's
            // latency (about 0.15 s over Bluetooth). They are placed there: when they were heard.
            if (std::isfinite(at) && std::abs(at - current) > 5) at = NAN;
            if (std::isfinite(at)) s.lead = at - current;
            else ++s.untimed;
            s.resampled.clear();
            s.resampler->process(s.mono.data(), s.mono.size(), s.resampled);
            ++s.packets;
            s.captured += frames;
            deliver(index, s.resampled.data(), s.resampled.size(), at);
        }
    }
    void publish() {
        Json result = Json::array();
        for (const auto& s : sources) {
            Json row = {{"source", s.name}, {"device", utf8(s.device_name)}, {"open", static_cast<bool>(s.capture)}, {"opens", s.opens},
                        {"packets", s.packets}, {"captured_seconds", s.format.rate ? double(s.captured) / s.format.rate : 0.0},
                        {"silence_filled_seconds", double(s.silence) / conversation_rate}, {"dropped_seconds", double(s.dropped) / conversation_rate},
                        {"peak", s.peak}, {"untimed_packets", s.untimed}, {"timestamp_lead_seconds", s.lead}};
            if (s.format.rate) row["format"] = std::to_string(s.format.rate) + " Hz, " + std::to_string(s.format.channels) + " ch, " + sample_type_name(s.format.type);
            if (!s.error.empty()) row["error"] = s.error;
            result.push_back(std::move(row));
        }
        std::lock_guard lock(mutex);
        published = {{"sources", result}, {"frames", wav.frames()}, {"channels", "left: microphone, right: computer sound"}, {"seconds", double(wav.frames()) / conversation_rate}};
    }
    void run(std::promise<void> opened) noexcept {
        bool announced = false;
        try {
            ComApartment com;
            ComPtr<IMMDeviceEnumerator> devices;
            check_hr(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&devices)), "Open the audio devices");
            const bool microphone = try_open(devices.Get(), sources[0], 0), computer = try_open(devices.Get(), sources[1], 0);
            if (!microphone && !computer) throw std::runtime_error("Neither the microphone nor the computer's sound can be recorded: " + sources[1].error);
            {
                std::lock_guard lock(mutex);
                if (!microphone) warning = "Microphone unavailable (" + sources[0].error + "): recording the computer's sound only";
                if (!computer) warning = "Computer sound unavailable (" + sources[1].error + "): recording the microphone only";
            }
            active = true;
            announced = true;
            opened.set_value();
            double next_header = 2, next_check = 1, next_publish = 0;
            while (!stopping.load()) {
                const double current = now();
                for (int i = 0; i < 2; ++i) if (!sources[i].capture && current >= sources[i].retry_at) try_open(devices.Get(), sources[i], current);
                // Following the Windows default: a headset plugged in mid-call becomes the source.
                if (current >= next_check) {
                    next_check = current + 1;
                    for (auto& s : sources) {
                        if (!s.capture || !s.follows_default()) continue;
                        ComPtr<IMMDevice> device;
                        try { device = endpoint(devices.Get(), s); if (id_of(device.Get()) == s.device_id) continue; }
                        catch (const std::exception&) { continue; }
                        log(std::string("conversation: the default device for ") + s.name + " changed");
                        try_open(devices.Get(), s, current);
                    }
                }
                for (int i = 0; i < 2; ++i) drain(i, current);
                for (int i = 0; i < 2; ++i) { auto n = sources[i].aligner.idle(current); mix.silence(i, n); sources[i].silence += n; }
                if (auto out = mix.take(); !out.empty()) wav.write(out.data(), out.size() / 2);
                if (current >= next_header) { wav.update_header(); next_header = current + 2; }
                if (current >= next_publish) { publish(); next_publish = current + .5; }
                Sleep(10);
            }
            const double end = now();
            for (int i = 0; i < 2; ++i) {
                drain(i, end);
                auto& s = sources[i];
                if (s.resampler) { s.resampled.clear(); s.resampler->flush(s.resampled); deliver(i, s.resampled.data(), s.resampled.size(), NAN); }
                auto n = s.aligner.finish(end);
                mix.silence(i, n);
                s.silence += n;
                close(s);
            }
            if (auto out = mix.take(true); !out.empty()) wav.write(out.data(), out.size() / 2);
            wav.close();
            publish();
        } catch (const std::exception& e) {
            for (auto& s : sources) close(s);
            try { wav.close(); } catch (...) {}
            {
                std::lock_guard lock(mutex);
                error = e.what();
            }
            log(std::string("conversation: ") + e.what());
            if (!announced) opened.set_exception(std::current_exception());
            else publish();
        }
        stopped_at = qpc_100ns();
        active = false;
    }
};

ConversationRecorder::ConversationRecorder() : impl_(std::make_unique<Impl>()) {
    impl_->sources[0].name = "microphone";
    impl_->sources[1].name = "computer sound";
    impl_->sources[1].loopback = true;
}
ConversationRecorder::~ConversationRecorder() { stop(); }

void ConversationRecorder::start(const Json& config, const fs::path& wav) {
    std::lock_guard lifecycle(impl_->lifecycle);
    if (impl_->worker.joinable()) throw std::runtime_error("A conversation is already being recorded");
    // The microphone dictation uses: native_microphone, or the Windows default.
    const auto selected = config.find("native_microphone");
    if (selected != config.end() && !selected->is_null()) {
        if (!selected->is_number_integer()) throw std::runtime_error("native_microphone must be an integer or null");
        const int index = selected->get<int>();
        if (index < 0 || static_cast<UINT>(index) >= waveInGetNumDevs())
            throw std::runtime_error("Selected native microphone is unavailable; select another input in Settings");
        impl_->sources[0].wave_id = static_cast<UINT>(index);
    }
    impl_->wav.open(wav, 2);
    impl_->started = qpc_100ns();
    impl_->stopping = false;
    std::promise<void> opened;
    auto ready = opened.get_future();
    impl_->worker = std::thread([this, opened = std::move(opened)]() mutable { impl_->run(std::move(opened)); });
    try { ready.get(); }
    catch (...) {
        impl_->worker.join();
        throw;
    }
}

void ConversationRecorder::stop() {
    std::lock_guard lifecycle(impl_->lifecycle);
    if (!impl_->worker.joinable()) return;
    impl_->stopping = true;
    impl_->worker.join();
}

bool ConversationRecorder::running() const { return impl_->active; }
double ConversationRecorder::seconds() const {
    if (!impl_->started) return 0;
    const long long end = impl_->active ? qpc_100ns() : impl_->stopped_at.load();
    return end > impl_->started ? static_cast<double>(end - impl_->started) / 1e7 : 0;
}
std::string ConversationRecorder::error() const { std::lock_guard lock(impl_->mutex); return impl_->error; }
std::string ConversationRecorder::warning() const { std::lock_guard lock(impl_->mutex); return impl_->warning; }
Json ConversationRecorder::stats() const { std::lock_guard lock(impl_->mutex); return impl_->published; }

std::vector<float> decode_audio(const fs::path& file) {
    if (!fs::is_regular_file(file)) throw std::runtime_error("Audio file does not exist");
    ComApartment com;
    MediaFoundation mf;
    ComPtr<IMFSourceReader> reader;
    check_hr(MFCreateSourceReaderFromURL(file.c_str(), nullptr, &reader), "Open audio file (Media Foundation)");
    check_hr(reader->SetStreamSelection(MF_SOURCE_READER_ALL_STREAMS, FALSE), "Disable non-audio streams");
    check_hr(reader->SetStreamSelection(MF_SOURCE_READER_FIRST_AUDIO_STREAM, TRUE), "Select audio stream");
    ComPtr<IMFMediaType> type;
    check_hr(MFCreateMediaType(&type), "Create audio format");
    check_hr(type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio), "Set audio type");
    check_hr(type->SetGUID(MF_MT_SUBTYPE, MFAudioFormat_Float), "Set float samples");
    check_hr(type->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS, 1), "Set mono");
    check_hr(type->SetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, sample_rate), "Set 16 kHz");
    check_hr(type->SetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, 32), "Set float32");
    check_hr(type->SetUINT32(MF_MT_AUDIO_BLOCK_ALIGNMENT, sizeof(float)), "Set block alignment");
    check_hr(type->SetUINT32(MF_MT_AUDIO_AVG_BYTES_PER_SECOND, sample_rate * sizeof(float)), "Set data rate");
    check_hr(type->SetUINT32(MF_MT_ALL_SAMPLES_INDEPENDENT, TRUE), "Set sample independence");
    check_hr(reader->SetCurrentMediaType(MF_SOURCE_READER_FIRST_AUDIO_STREAM, nullptr, type.Get()),
             "Decode and resample audio to 16 kHz mono");
    std::vector<float> result;
    for (;;) {
        DWORD flags = 0;
        ComPtr<IMFSample> sample;
        check_hr(reader->ReadSample(MF_SOURCE_READER_FIRST_AUDIO_STREAM, 0, nullptr, &flags, nullptr, &sample), "Read audio");
        if (flags & MF_SOURCE_READERF_ERROR) throw std::runtime_error("Audio decoder reported an error");
        if (flags & MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED)
            throw std::runtime_error("Audio format changed mid-file; convert the file to WAV first");
        if (sample) {
            ComPtr<IMFMediaBuffer> buffer;
            check_hr(sample->ConvertToContiguousBuffer(&buffer), "Get audio buffer");
            BYTE* bytes = nullptr;
            DWORD length = 0;
            check_hr(buffer->Lock(&bytes, nullptr, &length), "Lock audio buffer");
            try {
                if (length % sizeof(float)) throw std::runtime_error("Decoder returned a partial float sample");
                const std::size_t count = length / sizeof(float);
                if (result.size() + count > maximum_samples) throw std::runtime_error("Audio file exceeds the four-hour limit");
                const auto old_size = result.size();
                result.resize(old_size + count);
                std::memcpy(result.data() + old_size, bytes, length);
                for (auto i = old_size; i < result.size(); ++i)
                    result[i] = std::isfinite(result[i]) ? std::clamp(result[i], -1.0f, 1.0f) : 0.0f;
            } catch (...) { buffer->Unlock(); throw; }
            check_hr(buffer->Unlock(), "Unlock audio buffer");
        }
        if (flags & MF_SOURCE_READERF_ENDOFSTREAM) break;
    }
    if (result.empty()) throw std::runtime_error("Audio file contains no decoded samples");
    return result;
}
}
