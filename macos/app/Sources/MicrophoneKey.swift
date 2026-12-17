import Foundation
import IOKit.hid

enum MicKey: String {
    case f5 = "F5"
    case voice = "Voice Command"

    static func decode(page: UInt32, usage: UInt32) -> Self? {
        switch (Int(page), Int(usage)) {
        case (kHIDPage_KeyboardOrKeypad, kHIDUsage_KeyboardF5): return .f5
        case (kHIDPage_Consumer, kHIDUsage_Csmr_VoiceCommand): return .voice
        default: return nil
        }
    }
}

struct KeyGesture {
    enum Action { case start, end }
    private enum Source: Equatable { case binding, microphone(MicKey) }
    private var held: Source?
    private var began = 0.0
    private var startedHere = false

    let tapThreshold: Double

    init(tapThreshold: Double = 0.45) { self.tapThreshold = tapThreshold }

    // A HotKey instance delivers edges for exactly one binding.
    mutating func receive(down: Bool, time: Double, phase: Session.Phase) -> Action? {
        receive(.binding, down: down, time: time, phase: phase)
    }

    mutating func receive(_ key: MicKey, down: Bool, time: Double, phase: Session.Phase) -> Action? {
        receive(.microphone(key), down: down, time: time, phase: phase)
    }

    private mutating func receive(_ key: Source, down: Bool, time: Double, phase: Session.Phase) -> Action? {
        if down {
            guard held == nil else { return nil }
            held = key
            began = time
            startedHere = phase == .idle
            switch phase {
            case .idle: return .start
            case .recording, .preparing: return .end
            case .recognizing, .delivering: return nil
            }
        }
        guard held == key else { return nil }
        held = nil
        guard startedHere, time - began >= tapThreshold, phase == .recording || phase == .preparing else { return nil }
        return .end
    }
}

final class MicrophoneKey {
    private let manager: IOHIDManager
    private let receive: (MicKey, Bool, Double) -> Void
    private let secondsPerTick: Double

    init?(optedIn: Bool = false, _ receive: @escaping (MicKey, Bool, Double) -> Void) {
        guard optedIn, IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted else { return nil }
        manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        self.receive = receive
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        secondsPerTick = Double(info.numer) / Double(info.denom) / 1e9
        let devices = [
            [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard],
            [kIOHIDDeviceUsagePageKey: kHIDPage_Consumer, kIOHIDDeviceUsageKey: kHIDUsage_Csmr_ConsumerControl]
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, devices as CFArray)
        let elements = [
            [kIOHIDElementUsagePageKey: kHIDPage_KeyboardOrKeypad, kIOHIDElementUsageKey: kHIDUsage_KeyboardF5],
            [kIOHIDElementUsagePageKey: kHIDPage_Consumer, kIOHIDElementUsageKey: kHIDUsage_Csmr_VoiceCommand]
        ]
        IOHIDManagerSetInputValueMatchingMultiple(manager, elements as CFArray)
        IOHIDManagerRegisterInputValueCallback(manager, { context, result, _, value in
            guard result == kIOReturnSuccess, let context else { return }
            let element = IOHIDValueGetElement(value)
            guard let key = MicKey.decode(page: IOHIDElementGetUsagePage(element),
                                          usage: IOHIDElementGetUsage(element)) else { return }
            let monitor = Unmanaged<MicrophoneKey>.fromOpaque(context).takeUnretainedValue()
            let seconds = Double(IOHIDValueGetTimeStamp(value)) * monitor.secondsPerTick
            monitor.receive(key, IOHIDValueGetIntegerValue(value) != 0, seconds)
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        guard IOHIDManagerOpen(manager, 0) == kIOReturnSuccess else { return nil }
    }

    deinit {
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerClose(manager, 0)
    }
}
