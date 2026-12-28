import Carbon
import CoreGraphics
import Foundation

enum ShortcutMode: String, CaseIterable, Codable {
    case dictation, cleanup, command, cancel
}

struct ModeShortcut: Hashable, Codable {
    var keyCode: UInt32?
    var modifiers: UInt32

    fileprivate var microphone: Bool { keyCode == UInt32(kVK_F5) && modifiers == 0 }
    fileprivate var size: Int { modifiers.nonzeroBitCount + (keyCode == nil ? 0 : 1) }

    fileprivate func contains(_ other: Self) -> Bool {
        (other.keyCode == nil || keyCode == other.keyCode) && modifiers & other.modifiers == other.modifiers
    }
}

struct ModeShortcutSettings: Equatable, Codable {
    private var bindings: [ShortcutMode: ModeShortcut] = [
        .dictation: ModeShortcut(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | optionKey)),
        .cleanup: ModeShortcut(keyCode: UInt32(kVK_Return), modifiers: UInt32(controlKey | optionKey)),
        .command: ModeShortcut(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(controlKey | optionKey)),
        .cancel: ModeShortcut(keyCode: UInt32(kVK_Escape), modifiers: 0)
    ]
    var tapThreshold = 0.45
    var hotkeyGrace = 0.2
    fileprivate static let preference = "modeShortcuts.v1"

    init() {}

    subscript(_ mode: ShortcutMode) -> ModeShortcut? {
        get { bindings[mode] }
        set { bindings[mode] = newValue }
    }

    static func saved(in defaults: UserDefaults = .standard) -> Self {
        if let data = defaults.data(forKey: preference),
           let saved = try? JSONDecoder().decode(Self.self, from: data),
           (try? saved.validate()) != nil { return saved }
        var result = Self()
        let old = HotKey.savedBinding(in: defaults)
        let dictation = ModeShortcut(keyCode: old.keyCode, modifiers: old.modifierMask)
        for mode in ShortcutMode.allCases where result[mode] == dictation { result[mode] = nil }
        result[.dictation] = dictation
        return result
    }

    fileprivate func validate() throws {
        guard (0.1...3).contains(tapThreshold), (0...1).contains(hotkeyGrace) else {
            throw Failure("Tap threshold must be 0.1–3 s and chord grace 0–1 s.")
        }
        let allowed = UInt32(controlKey | optionKey | shiftKey | cmdKey)
        var owners: [ModeShortcut: ShortcutMode] = [:]
        for mode in ShortcutMode.allCases {
            guard let chord = self[mode] else { continue }
            let validKey = chord.keyCode.map { $0 < 128 && !(54...63).contains($0) } ?? (chord.modifiers != 0)
            guard validKey, chord.modifiers & ~allowed == 0 else { throw Failure("Invalid shortcut for \(mode.rawValue).") }
            if let other = owners.updateValue(mode, forKey: chord) {
                throw Failure("\(other.rawValue) and \(mode.rawValue) share the same shortcut.")
            }
        }
    }

    fileprivate var needsQuartz: Bool {
        bindings.values.contains { chord in
            chord.keyCode == nil || bindings.values.contains { $0 != chord && $0.contains(chord) }
        }
    }

    var needsInputMonitoring: Bool { needsQuartz || needsMicrophone }

    fileprivate var needsMicrophone: Bool { bindings.values.contains(where: \.microphone) }
}

// All installation, callbacks, phase changes and destruction run on the main thread.
final class ModeShortcuts {
    enum Action: Equatable { case start(ShortcutMode), selectMode(ShortcutMode), end, cancel }
    private let defaults: UserDefaults
    private let phase: () -> Session.Phase
    private let receive: (Action) -> Void
    private(set) var settings: ModeShortcutSettings
    private var installed = false
    private var carbon: [ModeShortcut: CarbonKey] = [:]
    private var tap: ShortcutTap?
    private var microphone: MicrophoneKey?
    private var micKeys = Set<MicKey>()
    private var quartzCodes = Set<UInt32>()
    private var quartzModifiers: UInt32 = 0
    private var held = Set<ModeShortcut>()
    private var startingPress: (mode: ShortcutMode, time: Double)?

    var settingsWindowIsKey = false
    private var capture: ((ModeShortcut) -> Void)?

    func beginCapture(_ receiveChord: @escaping (ModeShortcut) -> Void) -> Bool {
        guard phase() == .idle, held.isEmpty else { return false }
        capture = receiveChord
        return true
    }

    func endCapture() {
        capture = nil
    }

    init(defaults: UserDefaults = .standard, phase: @escaping () -> Session.Phase,
         receive: @escaping (Action) -> Void) {
        self.defaults = defaults
        self.phase = phase
        self.receive = receive
        settings = .saved(in: defaults)
    }

    func start() throws {
        guard !installed else { return }
        try install(settings)
    }

    func apply(_ value: ModeShortcutSettings, confirmF5: Bool = false) throws {
        guard phase() == .idle, held.isEmpty else {
            throw Failure("Finish the session and release the shortcut before changing it.")
        }
        try value.validate()
        guard !value.needsMicrophone || settings.needsMicrophone || confirmF5 else { throw Failure(HotKey.f5Warning) }
        let data = try JSONEncoder().encode(value)
        try install(value)
        defaults.set(data, forKey: ModeShortcutSettings.preference)
    }

    private func register(_ chord: ModeShortcut) throws -> CarbonKey {
        guard let code = chord.keyCode else { throw Failure("Missing shortcut key.") }
        return try CarbonKey(code: code, modifiers: chord.modifiers) { [weak self] down, time in
            self?.registeredEvent(chord, down: down, time: time)
        }
    }

    // Exclusive Carbon shortcuts bypass the AppKit responder. Feed the same draft
    // recorder while keeping registrations intact until the user saves.
    func registeredEvent(_ chord: ModeShortcut, down: Bool, time: Double) {
        let recorder = capture
        if tap == nil { edge(chord, down: down, time: time) }
        if down { recorder?(chord) }
    }

    private func install(_ value: ModeShortcutSettings) throws {
        // Stage new resources alongside the live set. Reuse registrations even when roles swap.
        var next: [ModeShortcut: CarbonKey] = [:]
        var nextTap: ShortcutTap?
        if value.needsQuartz {
            nextTap = try tap ?? ShortcutTap { [weak self] type, event in
                self?.quartzEvent(type, event)
            }
        }
        var nextMic: MicrophoneKey?
        if value.needsMicrophone {
            nextMic = microphone ?? MicrophoneKey(optedIn: true) { [weak self] key, down, time in
                self?.micEvent(key, down: down, time: time)
            }
            guard nextMic != nil else { throw Failure("Allow LocalSTT Input Monitoring for the microphone key.") }
        }
        for mode in ShortcutMode.allCases {
            guard let chord = value[mode], chord.keyCode != nil, !chord.microphone,
                  mode != .cancel || (nextTap == nil && phase() != .idle) else { continue }
            next[chord] = try carbon[chord] ?? register(chord)
        }
        carbon = next
        microphone = nextMic
        tap = nextTap
        settings = value
        installed = true
        clearInput()
    }

    @discardableResult
    func phaseChanged() -> String? {
        let current = phase()
        if current != .preparing && current != .recording { startingPress = nil }
        guard installed, tap == nil, let cancel = settings[.cancel], !cancel.microphone else { return nil }
        if current == .idle {
            carbon[cancel] = nil
            held.remove(cancel)
        } else if carbon[cancel] == nil {
            do { carbon[cancel] = try register(cancel) }
            catch { return error.localizedDescription }
        }
        return nil
    }

    private func clearInput() {
        startingPress = nil
        held.removeAll()
        micKeys.removeAll()
        quartzCodes.removeAll()
        quartzModifiers = 0
    }

    private func micEvent(_ key: MicKey, down: Bool, time: Double) {
        let recorder = capture
        let wasUp = micKeys.isEmpty
        if down { micKeys.insert(key) } else { micKeys.remove(key) }
        if tap != nil {
            matchQuartz(at: time)
        } else {
            edge(ModeShortcut(keyCode: UInt32(kVK_F5), modifiers: 0), down: !micKeys.isEmpty, time: time)
        }
        if down && wasUp { recorder?(ModeShortcut(keyCode: UInt32(kVK_F5), modifiers: 0)) }
    }

    private func quartzEvent(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let interrupted = startingPress != nil
            clearInput()
            if interrupted && (phase() == .preparing || phase() == .recording) { receive(.cancel) }
            return
        }
        guard let code = UInt32(exactly: event.getIntegerValueField(.keyboardEventKeycode)) else { return }
        if ShortcutMode.allCases.contains(where: { settings[$0]?.keyCode == code }) {
            if type == .keyDown { quartzCodes.insert(code) }
            if type == .keyUp { quartzCodes.remove(code) }
        }
        let flags = event.flags
        quartzModifiers = 0
        if flags.contains(.maskControl) { quartzModifiers |= UInt32(controlKey) }
        if flags.contains(.maskAlternate) { quartzModifiers |= UInt32(optionKey) }
        if flags.contains(.maskShift) { quartzModifiers |= UInt32(shiftKey) }
        if flags.contains(.maskCommand) { quartzModifiers |= UInt32(cmdKey) }
        matchQuartz(at: Double(event.timestamp) / 1e9)
    }

    private func matchQuartz(at time: Double) {
        let matches = ShortcutMode.allCases.compactMap { settings[$0] }.filter { chord in
            guard quartzModifiers & chord.modifiers == chord.modifiers else { return false }
            guard let code = chord.keyCode else { return true }
            return quartzCodes.contains(code) || (code == UInt32(kVK_F5) && !micKeys.isEmpty)
        }
        update(Set(matches), time: time)
    }

    private func edge(_ chord: ModeShortcut, down: Bool, time: Double) {
        var next = held
        if down { next.insert(chord) } else { next.remove(chord) }
        update(next, time: time)
    }

    // A press starts when the first mode chord matches and ends when the last one releases.
    func update(_ next: Set<ModeShortcut>, time: Double) {
        let previous = held
        held = next
        guard previous != next, capture == nil else { return }
        let current = phase()
        if let cancel = settings[.cancel], next.contains(cancel) {
            startingPress = nil
            if !previous.contains(cancel), current != .idle { receive(.cancel) }
            return
        }

        let wasHeld = ShortcutMode.allCases.contains {
            $0 != .cancel && settings[$0].map(previous.contains) == true
        }
        let mode = ShortcutMode.allCases.filter {
            $0 != .cancel && settings[$0].map(next.contains) == true
        }.max { (settings[$0]?.size ?? 0) < (settings[$1]?.size ?? 0) }
        let recording = current == .preparing || current == .recording

        guard let mode else {
            if let press = startingPress {
                startingPress = nil
                if recording && time >= press.time + settings.tapThreshold { receive(.end) }
            }
            return
        }

        if !wasHeld {
            switch current {
            case .idle:
                guard !settingsWindowIsKey else { return }
                startingPress = (mode, time)
                receive(.start(mode))
                if phase() == .idle { startingPress = nil }
            case .preparing, .recording:
                startingPress = nil
                receive(.end)
            case .recognizing, .delivering: break
            }
        } else if recording, let press = startingPress, press.mode == .dictation, mode == .cleanup,
                  let dictation = settings[.dictation], previous.contains(dictation), next.contains(dictation),
                  let cleanup = settings[.cleanup], cleanup.contains(dictation), !previous.contains(cleanup),
                  settings.hotkeyGrace > 0, time >= press.time, time <= press.time + settings.hotkeyGrace {
            startingPress = (.cleanup, press.time)
            receive(.selectMode(.cleanup))
        }
    }
}

private final class ShortcutTap {
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private let receive: (CGEventType, CGEvent) -> Void

    init(_ receive: @escaping (CGEventType, CGEvent) -> Void) throws {
        self.receive = receive
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard CGPreflightListenEventAccess(),
              let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                    options: .listenOnly, eventsOfInterest: mask, callback: { _, type, event, context in
                        if let context {
                            let tap = Unmanaged<ShortcutTap>.fromOpaque(context).takeUnretainedValue()
                            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput, let port = tap.port {
                                CGEvent.tapEnable(tap: port, enable: true)
                            }
                            tap.receive(type, event)
                        }
                        return Unmanaged.passUnretained(event)
                    }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            throw Failure("Allow LocalSTT Input Monitoring to use modifier-only or nested shortcuts.")
        }
        self.port = port
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    deinit {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let port { CFMachPortInvalidate(port) }
    }
}
