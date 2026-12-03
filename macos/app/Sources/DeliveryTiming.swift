import Foundation

struct DeliveryTiming {
    let interval: TimeInterval
    let restoreDelay: TimeInterval

    init(_ defaults: UserDefaults = .standard) {
        let oldSpeed = (defaults.object(forKey: "typingSpeed") as? NSNumber)?.doubleValue
        let oldInterval = oldSpeed.flatMap { $0 > 0 ? 1 / $0 : nil }
        interval = Self.duration(defaults, "typewrite_interval_seconds", fallback: oldInterval ?? 0.001, maximum: 1)
        restoreDelay = Self.duration(defaults, "paste_restore_delay_seconds", fallback: 0.8, maximum: 10)
    }

    private static func duration(_ defaults: UserDefaults, _ key: String, fallback: Double, maximum: Double) -> Double {
        let value = (defaults.object(forKey: key) as? NSNumber)?.doubleValue ?? fallback
        return value.isFinite ? min(maximum, max(0, value)) : fallback
    }
}
