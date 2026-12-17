import AppKit

let suite = "LocalSTT.SettingsTests." + UUID().uuidString
let defaults = UserDefaults(suiteName: suite)!
let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
defer {
    defaults.removePersistentDomain(forName: suite)
    try? FileManager.default.removeItem(at: directory)
}
let url = directory.appendingPathComponent("history.jsonl")
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
var attempts = [ModeShortcutSettings]()
var allow = false
var keyboardOpens = 0
var phase = Session.Phase.idle
var actions = [ModeShortcuts.Action]()
let keys = ModeShortcuts(defaults: defaults, phase: { phase }) { action in
    actions.append(action)
    switch action {
    case .start: phase = .recording
    case .end, .cancel: phase = .idle
    case .selectMode: break
    }
}
let controller = SettingsWindowController(defaults: defaults, historyURL: url, shortcutEvents: keys, openKeyboardPane: { keyboardOpens += 1; return true }) { draft in
    attempts.append(draft)
    guard allow else { throw Failure("Shortcut conflict") }
    // Production ModeShortcuts.apply owns this atomic preference.
    defaults.set(try JSONEncoder().encode(draft), forKey: "modeShortcuts.v1")
}
let window = controller.window!
let root = window.contentView!
func views(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(views) }
let tabs = views(root).compactMap { $0 as? NSTabView }.first!
let sidebar = views(root).compactMap { $0 as? NSTableView }.first!
let expected = ["Общие", "Аудио", "Горячие клавиши", "Ввод текста", "Голосовые команды", "Очистка с ИИ",
                "История", "Производительность", "API", "Диагностика", "Дополнительно"]
precondition(sidebar.numberOfRows == 11 && tabs.tabViewItems.map(\.label) == expected)
let controls = views(root) + tabs.tabViewItems.flatMap { views($0.view!) }
func button(_ title: String) -> NSButton { controls.compactMap { $0 as? NSButton }.first { $0.title == title }! }
func click(_ control: NSControl) { precondition(control.sendAction(control.action, to: control.target)) }
func field(_ key: String) -> NSTextField { controls.compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == key }! }
func select(_ section: Int) {
    sidebar.selectRowIndexes(IndexSet(integer: section), byExtendingSelection: false)
    window.contentView!.layoutSubtreeIfNeeded()
    precondition(tabs.selectedTabViewItem === tabs.tabViewItem(at: section))
}

controller.show()
// A held dictation must complete even when Settings becomes key or the
// user clicks a recorder before releasing the dictation shortcut.
select(2)
let dictation = keys.settings[.dictation]!
let commandRecorder = controls.compactMap { $0 as? NSButton }.first {
    $0.accessibilityLabel() == "Записать сочетание: Голосовая команда"
}!
func focusSettings(_ active: Bool) {
    NotificationCenter.default.post(name: active ? NSWindow.didBecomeKeyNotification : NSWindow.didResignKeyNotification,
                                    object: window)
}
focusSettings(true)
keys.registeredEvent(dictation, down: true, time: 0)
keys.registeredEvent(dictation, down: false, time: 0.1)
precondition(actions.isEmpty, "A shortcut started recording over Settings")
focusSettings(false)
keys.registeredEvent(dictation, down: true, time: 1)
focusSettings(true)
click(commandRecorder)
precondition(commandRecorder.title == "Записать…")
keys.registeredEvent(dictation, down: false, time: 2)
precondition(actions == [.start(.dictation), .end])

// Carbon delivers this chord directly. The recorder must see Space, even
// though AppKit only receives modifier changes, and dispatch no action.
let clearDictation = controls.compactMap { $0 as? NSButton }.first {
    $0.accessibilityLabel() == "Сбросить сочетание: Диктовка"
}!
click(clearDictation)
click(commandRecorder)
precondition(commandRecorder.title == "Нажмите клавиши…")
keys.registeredEvent(dictation, down: true, time: 3)
keys.registeredEvent(dictation, down: false, time: 4)
precondition(commandRecorder.title == "Записать…" && actions.count == 2 && attempts.isEmpty)
allow = true
click(button("Сохранить"))
precondition(attempts.count == 1 && attempts[0][.dictation] == nil && attempts[0][.command] == dictation)
precondition(ModeShortcutSettings.saved(in: defaults) == attempts[0])

// Resigning key can leave the same first responder installed in NSWindow.
click(commandRecorder)
focusSettings(false)
precondition(commandRecorder.title == "Записать…")
keys.registeredEvent(dictation, down: true, time: 5)
keys.registeredEvent(dictation, down: false, time: 6)
precondition(actions == [.start(.dictation), .end, .start(.dictation), .end])

for cancel in [false, true] {
    focusSettings(false)
    keys.registeredEvent(dictation, down: true, time: 7)
    keys.registeredEvent(dictation, down: false, time: 7.1)
    precondition(phase == .recording)
    focusSettings(true)
    let stop = cancel ? keys.settings[.cancel]! : dictation
    keys.registeredEvent(stop, down: true, time: 8)
    keys.registeredEvent(stop, down: false, time: 8.1)
    precondition(phase == .idle && actions.last == (cancel ? .cancel : .end))
}
defaults.removeObject(forKey: "modeShortcuts.v1")
click(button("Отменить изменения"))
attempts.removeAll()
allow = false
window.setContentSize(window.contentMinSize)
for appearance in [NSAppearance.Name.aqua, .darkAqua] {
    window.appearance = NSAppearance(named: appearance)
    for section in expected.indices {
        select(section)
        let scroll = views(tabs.selectedTabViewItem!.view!).compactMap { $0 as? NSScrollView }.first!
        let doc = scroll.documentView!
        precondition(scroll.hasVerticalScroller && scroll.contentSize.width > 450)
        precondition(abs(scroll.contentSize.width - doc.frame.width) < 1)
        for control in views(doc).compactMap({ $0 as? NSControl }) where !control.isHidden {
            let bounds = control.convert(control.bounds, to: doc)
            precondition(bounds.minX >= -1 && bounds.maxX <= doc.bounds.width + 1, "Horizontal overflow on " + expected[section])
        }
        if section == 4 {
            precondition(doc.frame.height > scroll.contentSize.height)
            doc.scrollToVisible(NSRect(x: 0, y: doc.frame.height - 1, width: 1, height: 1))
            precondition(scroll.contentView.bounds.origin.y > 0)
        }
    }
}

let save = button("Сохранить"), discard = button("Отменить изменения")
let interval = field("typewrite_interval_seconds"), delay = field("paste_restore_delay_seconds")
precondition(interval.doubleValue == 0.001 && delay.doubleValue == 0.8)
defaults.set(80, forKey: "typingSpeed")
click(discard)
precondition(interval.doubleValue == 1.0 / 80)
select(3)
interval.stringValue = "0,125"
select(4)
field("command_poll_seconds").stringValue = "2"
select(2)
precondition(keyboardOpens == 0)
click(button("F5 для диктовки"))
precondition(keyboardOpens == 1)
field("hotkey_tap_seconds").stringValue = "0.61"
select(8)
field("api_port").stringValue = "65536"
click(save)
precondition(sidebar.selectedRow == 8 && attempts.isEmpty)
field("api_port").stringValue = "7788"
click(save)
precondition(attempts.count == 1 && attempts[0][.dictation]?.keyCode == 96 && attempts[0].tapThreshold == 0.61)
precondition(defaults.object(forKey: "api_port") == nil && defaults.object(forKey: "typewrite_interval_seconds") == nil)
click(discard)
precondition(interval.doubleValue == 1.0 / 80 && field("api_port").integerValue == 7777)
precondition(field("command_poll_seconds").doubleValue == 0.9 && field("hotkey_tap_seconds").doubleValue == 0.45)

select(10)
field("allowed_languages").stringValue = "auto, ru, de"
field("preferred_ollama_cleanup_models").stringValue = "qwen3:4b, qwen3:1.7b"
select(0)
let language = field("language") as! NSComboBox
precondition(language.objectValues as? [String] == ["auto", "ru", "de"])
language.stringValue = "de"
select(2)
click(button("F5 для диктовки"))
field("hotkey_tap_seconds").stringValue = "0.75"
select(3)
interval.stringValue = "0,025"
allow = true
click(save)
precondition(attempts.count == 2 && ModeShortcutSettings.saved(in: defaults).tapThreshold == 0.75)
precondition(DeliveryTiming(defaults).interval == 0.025 && defaults.string(forKey: "language") == "de")
precondition(defaults.string(forKey: "preferred_ollama_cleanup_models") == "qwen3:4b, qwen3:1.7b")
defaults.set(40, forKey: "typingSpeed")
click(discard)
precondition(interval.doubleValue == 0.025)
for invalid in ["NaN", "-0.1", "1.01"] {
    interval.stringValue = invalid
    click(save)
    precondition(DeliveryTiming(defaults).interval == 0.025)
}
for valid in ["0", "1"] {
    interval.stringValue = valid
    click(save)
    precondition(DeliveryTiming(defaults).interval == Double(valid)!)
}
precondition(attempts.count == 2)

select(6)
try "{\"ts\":\"first\",\"text\":\"one\"}\ninvalid\n{\"ts\":\"last\",\"text\":\"two\"}\n".write(to: url, atomically: true, encoding: .utf8)
click(button("Показать последние записи"))
precondition(field("recentHistory").stringValue == "last\ntwo\n\nfirst\none")
func dismissClear(_ response: NSApplication.ModalResponse) {
    click(button("Очистить…"))
    let sheet = window.attachedSheet!
    window.endSheet(sheet, returnCode: response)
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.15))
}
dismissClear(.alertFirstButtonReturn)
precondition(FileManager.default.fileExists(atPath: url.path))
dismissClear(.alertSecondButtonReturn)
precondition(!FileManager.default.fileExists(atPath: url.path))
select(3)
interval.stringValue = "0,015"
click(save)
window.close()
controller.show()
precondition(interval.doubleValue == 0.015)
interval.stringValue = "1"
window.close()
controller.show()
precondition(interval.doubleValue == 0.015)
window.close()
print("PASS: 11 sidebar sections, scrolling and minimum layout, transactional Save/Discard, shortcuts, numeric migration and validation, language choices, recent history and confirmed deletion")
