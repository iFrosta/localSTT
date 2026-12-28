import Carbon
import Foundation

// Drive the production snapshot handler without installing global shortcuts or event taps.
func shortcutTests(_ defaults: UserDefaults) throws {
    let dictation = ModeShortcut(keyCode: nil, modifiers: UInt32(controlKey | optionKey))
    let cleanup = ModeShortcut(keyCode: nil, modifiers: UInt32(controlKey | optionKey | shiftKey))
    let command = ModeShortcut(keyCode: nil, modifiers: UInt32(controlKey | optionKey | cmdKey))
    let cancel = ModeShortcut(keyCode: UInt32(kVK_Escape), modifiers: 0)
    var settings = ModeShortcutSettings()
    precondition(settings.hotkeyGrace == 0.2)
    settings[.dictation] = dictation
    settings[.cleanup] = cleanup
    settings[.command] = command
    settings[.cancel] = cancel

    typealias Action = ModeShortcuts.Action
    func run(_ name: String, _ steps: [(Double, Set<ModeShortcut>)], _ expected: [Action],
             phase initialPhase: Session.Phase = .idle, grace: Double = 0.2) throws {
        settings.hotkeyGrace = grace
        defaults.set(try JSONEncoder().encode(settings), forKey: "modeShortcuts.v1")
        var phase = initialPhase
        var actions: [Action] = []
        let shortcuts = ModeShortcuts(defaults: defaults, phase: { phase }) { action in
            actions.append(action)
            switch action {
            case .start: phase = .preparing
            case .end: phase = .recognizing
            case .cancel: phase = .idle
            case .selectMode: break
            }
        }
        for (time, held) in steps {
            shortcuts.update(held, time: time)
            shortcuts.phaseChanged()
        }
        guard actions == expected else { throw Failure("\(name): expected \(expected), got \(actions)") }
    }

    try run("command extensions during and after grace", [
        (0, [dictation]), (0.1, [dictation, command]), (0.15, [dictation]),
        (0.4, [dictation, command]), (0.5, [dictation]), (0.6, [])
    ], [.start(.dictation), .end])

    try run("cleanup upgrades once and releases with its prefix", [
        (1, [dictation]), (1.1, [dictation, cleanup]), (1.12, [dictation]),
        (1.14, [dictation, cleanup]), (1.16, [dictation, cleanup, command]),
        (1.5, [dictation]), (1.6, [])
    ], [.start(.dictation), .selectMode(.cleanup), .end])

    try run("grace endpoint", [
        (1, [dictation]), (1.2, [dictation, cleanup])
    ], [.start(.dictation), .selectMode(.cleanup)])
    try run("late cleanup", [
        (0, [dictation]), (0.201, [dictation, cleanup]), (0.5, [])
    ], [.start(.dictation), .end])
    try run("disabled grace", [
        (0, [dictation]), (0, [dictation, cleanup]), (0.5, [])
    ], [.start(.dictation), .end], grace: 0)

    try run("command stays selected after releasing its extension", [
        (0, [dictation, command]), (0.08, [dictation]), (0.1, [dictation, cleanup]), (0.5, [])
    ], [.start(.command), .end])
    try run("complete cleanup chord starts cleanup directly", [
        (0, [dictation, cleanup]), (0.05, [dictation]), (0.07, [dictation, command]), (0.5, [])
    ], [.start(.cleanup), .end])

    try run("tap toggles and a fresh command chord stops dictation", [
        (0, [dictation]), (0.05, []), (0.1, [dictation, command]), (0.15, []), (0.2, [dictation])
    ], [.start(.dictation), .end])
    try run("cancel wins over cleanup and suppresses the held prefix", [
        (0, [dictation]), (0.1, [dictation, cleanup, cancel]), (0.11, [dictation, cleanup]),
        (0.5, []), (0.6, [dictation, command])
    ], [.start(.dictation), .cancel, .start(.command)])
    try run("a shortcut stops a recording started outside the hotkeys", [
        (0, [dictation, command]), (0.1, [])
    ], [.end], phase: .recording)

    settings[.cleanup] = ModeShortcut(keyCode: UInt32(kVK_Return), modifiers: dictation.modifiers)
    let unrelated = ModeShortcut(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(cmdKey))
    settings[.command] = unrelated
    try run("an unrelated chord pressed during a hold is part of the same gesture", [
        (0, [dictation]), (0.1, [dictation, unrelated]), (0.5, [unrelated]), (0.6, [])
    ], [.start(.dictation), .end])

    defaults.removeObject(forKey: "modeShortcuts.v1")
    print("Shortcut tests passed")
}
