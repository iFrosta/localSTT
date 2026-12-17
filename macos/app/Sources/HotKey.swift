import Carbon
import Foundation

/// Create, reconfigure and release on the main thread.
public final class HotKey {
    public struct Modifiers: OptionSet {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }
        public static let control = Self(rawValue: UInt32(controlKey))
        public static let option = Self(rawValue: UInt32(optionKey))
        public static let shift = Self(rawValue: UInt32(shiftKey))
        public static let command = Self(rawValue: UInt32(cmdKey))
    }

    public enum Binding: Equatable {
        /// Hardware virtual key code and Carbon modifiers.
        case shortcut(keyCode: UInt32, modifiers: Modifiers)
        case microphoneF5

        public static let safeDefault = Self.shortcut(keyCode: UInt32(kVK_Space), modifiers: [.control, .option])

        /// Settings represents the physical microphone key as bare F5.
        public init?(keyCode: UInt32, modifiers: UInt32) {
            if keyCode == UInt32(kVK_F5), modifiers == 0 {
                self = .microphoneF5
            } else {
                self = .shortcut(keyCode: keyCode, modifiers: Modifiers(rawValue: modifiers))
            }
            guard valid else { return nil }
        }

        public var keyCode: UInt32 {
            switch self {
            case let .shortcut(code, _): return code
            case .microphoneF5: return UInt32(kVK_F5)
            }
        }

        public var modifierMask: UInt32 {
            switch self {
            case let .shortcut(_, modifiers): return modifiers.rawValue
            case .microphoneF5: return 0
            }
        }

        fileprivate var valid: Bool {
            switch self {
            case .microphoneF5: return true
            case let .shortcut(code, modifiers):
                let supported: Modifiers = [.control, .option, .shift, .command]
                return code < 128 && !(54...63).contains(code) && !modifiers.isEmpty
                    && modifiers.isSubset(of: supported)
            }
        }
    }

    public static let f5Warning = "The microphone/F5 key can also start Apple Dictation. To use it only with LocalSTT, change the Dictation shortcut in System Settings → Keyboard → Dictation."
    public private(set) var binding: Binding
    private let defaults: UserDefaults
    private let receive: (Bool, Double) -> Void
    private var held = false
    private var carbon: CarbonKey?
    private var microphone: MicrophoneKey?
    private var heldMic: MicKey?

    public static func savedBinding(in defaults: UserDefaults = .standard) -> Binding {
        guard let code = defaults.object(forKey: "hotKeyCode") as? UInt32,
              let modifiers = defaults.object(forKey: "hotKeyModifiers") as? UInt32 else { return .safeDefault }
        return Binding(keyCode: code, modifiers: modifiers) ?? .safeDefault
    }

    private init(binding: Binding, defaults: UserDefaults, receive: @escaping (Bool, Double) -> Void) throws {
        self.defaults = defaults
        self.receive = receive
        self.binding = binding
        try install(binding)
    }

    public convenience init(defaults: UserDefaults = .standard, receive: @escaping (Bool, Double) -> Void) throws {
        try self.init(binding: Self.savedBinding(in: defaults), defaults: defaults, receive: receive)
    }

    /// Install a selection directly when the saved binding could not be registered.
    public convenience init(initial: Binding, defaults: UserDefaults = .standard, confirmF5: Bool = false,
                            receive: @escaping (Bool, Double) -> Void) throws {
        guard initial != .microphoneF5 || confirmF5 else { throw Failure(Self.f5Warning) }
        try self.init(binding: initial, defaults: defaults, receive: receive)
        persistBinding()
    }

    private func persistBinding() {
        defaults.set(Int(binding.keyCode), forKey: "hotKeyCode")
        defaults.set(Int(binding.modifierMask), forKey: "hotKeyModifiers")
    }

    convenience init?(_ action: @escaping () -> Void) {
        try? self.init { down, _ in if down { action() } }
    }

    /// The caller presents f5Warning and requests Input Monitoring on explicit selection.
    public func setBinding(_ value: Binding, confirmF5: Bool = false) throws {
        guard value != binding else { return }
        guard !held else { throw Failure("Release the current shortcut before changing it.") }
        guard value != .microphoneF5 || confirmF5 else { throw Failure(Self.f5Warning) }
        try install(value)
        binding = value
        persistBinding()
    }

    private func edge(_ down: Bool, at time: Double) {
        guard down != held else { return }
        held = down
        receive(down, time)
    }

    private func install(_ value: Binding) throws {
        guard value.valid else { throw Failure("Choose a key with Control, Option, Shift or Command.") }
        switch value {
        case let .shortcut(code, modifiers):
            carbon = try CarbonKey(code: code, modifiers: modifiers.rawValue) { [weak self] down, time in
                self?.edge(down, at: time)
            }
            microphone = nil
        case .microphoneF5:
            guard let monitor = MicrophoneKey(optedIn: true, { [weak self] key, down, time in
                guard let self else { return }
                if down {
                    guard self.heldMic == nil else { return }
                    self.heldMic = key
                } else {
                    guard self.heldMic == key else { return }
                    self.heldMic = nil
                }
                self.edge(down, at: time)
            }) else { throw Failure("Cannot monitor F5. Check LocalSTT’s Input Monitoring permission.") }
            microphone = monitor
            carbon = nil
        }
    }
}

final class CarbonKey {
    private static var nextID: UInt32 = 0
    private let id: EventHotKeyID
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let receive: (Bool, Double) -> Void

    init(code: UInt32, modifiers: UInt32, receive: @escaping (Bool, Double) -> Void) throws {
        Self.nextID &+= 1
        id = EventHotKeyID(signature: 0x4C535454, id: Self.nextID)
        self.receive = receive
        let events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let target = GetApplicationEventTarget()
        let status = InstallEventHandler(target, { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            let key = Unmanaged<CarbonKey>.fromOpaque(context).takeUnretainedValue()
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout.size(ofValue: id), nil, &id) == noErr,
                  id.signature == key.id.signature, id.id == key.id.id else { return OSStatus(eventNotHandledErr) }
            key.receive(GetEventKind(event) == UInt32(kEventHotKeyPressed), GetEventTime(event))
            return noErr
        }, events.count, events, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { throw Failure("Cannot install shortcut handler (\(status)).") }
        let registration = RegisterEventHotKey(code, modifiers, id, target, UInt32(kEventHotKeyExclusive), &hotKey)
        guard registration == noErr else { throw Failure("Cannot register shortcut (\(registration)). Choose another combination.") }
    }

    deinit {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
    }
}
