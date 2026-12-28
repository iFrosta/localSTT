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
let expected = ["General", "Audio", "Hotkeys", "Text Input", "Voice Commands", "AI Cleanup",
                "History", "Performance", "API", "Diagnostics", "Advanced", "Dictionary", "Evaluation"]
precondition(sidebar.numberOfRows == 13 && tabs.tabViewItems.map(\.label) == expected)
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
    $0.accessibilityLabel() == "Record shortcut: Voice Command"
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
precondition(commandRecorder.title == "Record…")
keys.registeredEvent(dictation, down: false, time: 2)
precondition(actions == [.start(.dictation), .end])

// Carbon delivers this chord directly. The recorder must see Space, even
// though AppKit only receives modifier changes, and dispatch no action.
let clearDictation = controls.compactMap { $0 as? NSButton }.first {
    $0.accessibilityLabel() == "Clear shortcut: Dictation"
}!
click(clearDictation)
click(commandRecorder)
precondition(commandRecorder.title == "Press Shortcut…")
keys.registeredEvent(dictation, down: true, time: 3)
keys.registeredEvent(dictation, down: false, time: 4)
precondition(commandRecorder.title == "Record…" && actions.count == 2 && attempts.isEmpty)
allow = true
click(button("Save"))
precondition(attempts.count == 1 && attempts[0][.dictation] == nil && attempts[0][.command] == dictation)
precondition(ModeShortcutSettings.saved(in: defaults) == attempts[0])

// Resigning key can leave the same first responder installed in NSWindow.
click(commandRecorder)
focusSettings(false)
precondition(commandRecorder.title == "Record…")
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
click(button("Discard Changes"))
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

let save = button("Save"), discard = button("Discard Changes")
let interval = field("typewrite_interval_seconds"), delay = field("paste_restore_delay_seconds")
precondition(save.isHiddenOrHasHiddenAncestor)
interval.stringValue = "0.002"
NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: interval)
precondition(!save.isHiddenOrHasHiddenAncestor)
interval.stringValue = "0.001"
NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: interval)
precondition(save.isHiddenOrHasHiddenAncestor)
precondition(field("eval_keep").intValue == 50 && !defaults.bool(forKey: "eval_recording"))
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
click(button("Use F5 for Dictation"))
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
click(button("Use F5 for Dictation"))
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
click(button("Show Recent Transcripts"))
let historyView = controls.first { $0.identifier?.rawValue == "recentHistory" }!
let rows = views(historyView)
precondition(rows.compactMap { ($0 as? NSTextField)?.stringValue } == ["last", "two", "first", "one"])
precondition(rows.compactMap { $0 as? NSButton }.filter { $0.title == "Copy" }.count == 2)
let sample = """
{"ts":"2026-01-01T10:00:00Z","text":"old"}
malformed
{"ts":"2026-01-10T10:00:00Z","text":"new"}
"""
try sample.write(to: url, atomically: true, encoding: .utf8)
let records = TranscriptHistory(url: url)
let now = ISO8601DateFormatter().date(from: "2026-01-11T00:00:00Z")!
try records.prune(keeping: "forever", now: now)
let preserved = try String(contentsOf: url, encoding: .utf8)
precondition(preserved == sample)
try records.prune(keeping: nil, now: now)
let remaining = try records.recent()
let pruned = try String(contentsOf: url, encoding: .utf8)
precondition(remaining.map(\.text) == ["new"] && pruned.contains("malformed"))
func dismissClear(_ response: NSApplication.ModalResponse) {
    click(button("Clear History…"))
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
// The interface preference is separate from recognition and applies on Save.
final class LanguageChangeObserver: NSObject {
    private(set) var changes: [String] = []
    let defaults: UserDefaults

    init(defaults: UserDefaults) { self.defaults = defaults }
    @objc func changed() { changes.append(defaults.string(forKey: "interfaceLanguage") ?? "") }
}
let languageChange = Notification.Name("LocalSTT.InterfaceLanguageChanged")
let observer = LanguageChangeObserver(defaults: defaults)
NotificationCenter.default.addObserver(observer, selector: #selector(LanguageChangeObserver.changed),
                                       name: languageChange, object: nil)
defer { NotificationCenter.default.removeObserver(observer) }
func picker(_ key: String) -> NSPopUpButton {
    controls.compactMap { $0 as? NSPopUpButton }.first { $0.identifier?.rawValue == key }!
}
func hasLabel(_ text: String) -> Bool {
    controls.compactMap { $0 as? NSTextField }.contains { $0.stringValue == text }
}
func sidebarLabel(_ row: Int) -> String? {
    guard let cell = sidebar.view(atColumn: 0, row: row, makeIfNecessary: true) else { return nil }
    return views(cell).compactMap { $0 as? NSTextField }.first?.stringValue
}
let interfaceLanguage = picker("interfaceLanguage")
let deliveryMode = picker("deliveryMode")
let microphone = picker("microphoneUID")
controller.show()
select(0)
precondition(interfaceLanguage.itemTitles == ["English", "Русский"])
precondition(interfaceLanguage.selectedItem?.representedObject as? String == "en")
precondition(defaults.object(forKey: "interfaceLanguage") == nil)
precondition(window.title == "LocalSTT Settings")
precondition(sidebarLabel(2) == "Hotkeys")
precondition(deliveryMode.itemTitles == ["Type as Keystrokes", "Paste with ⌘V", "Accessibility (AX)"])

interfaceLanguage.selectItem(at: 1)
click(discard)
precondition(interfaceLanguage.indexOfSelectedItem == 0 && observer.changes.isEmpty)
interfaceLanguage.selectItem(at: 1)
select(3)
deliveryMode.selectItem(at: deliveryMode.indexOfItem(withRepresentedObject: "paste"))
interval.stringValue = "NaN"
click(save)
precondition(window.title == "LocalSTT Settings" && observer.changes.isEmpty)
precondition(defaults.object(forKey: "interfaceLanguage") == nil)
interval.stringValue = "0,015"
click(save)
precondition(observer.changes == ["ru"] && defaults.string(forKey: "interfaceLanguage") == "ru")
precondition(defaults.string(forKey: "language") == "de" && language.stringValue == "de")
precondition(defaults.string(forKey: "deliveryMode") == "paste")
precondition(deliveryMode.selectedItem?.representedObject as? String == "paste")
precondition(deliveryMode.itemTitles == ["Ввод с клавиатуры", "Вставка через ⌘V", "Accessibility (AX)"])
precondition(microphone.itemTitles.first == "Системный по умолчанию")
precondition(sidebar.selectedRow == 3 && sidebarLabel(2) == "Горячие клавиши")
precondition(window.title == "Настройки LocalSTT" && tabs.tabViewItem(at: 9).label == "Диагностика")
precondition(commandRecorder.accessibilityLabel() == "Записать сочетание: Голосовая команда")
precondition(commandRecorder.title == "Записать…")
precondition(hasLabel("Настройки сохранены."))
precondition(controls.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("Универсальный доступ: ") })

interval.stringValue = "NaN"
click(save)
precondition(hasLabel("«Интервал печати, с»: введите число от 0.0 до 1.0."))
window.close()
controller.show()
precondition(interfaceLanguage.selectedItem?.representedObject as? String == "ru")
precondition(tabs.tabViewItem(at: 3).label == "Ввод текста")

select(0)
interfaceLanguage.selectItem(at: 0)
click(save)
precondition(observer.changes == ["ru", "en"] && defaults.string(forKey: "interfaceLanguage") == "en")
precondition(tabs.tabViewItems.map(\.label) == expected)
precondition(sidebarLabel(2) == "Hotkeys" && hasLabel("Settings saved."))
click(save)
precondition(observer.changes == ["ru", "en"])
window.close()
print("PASS: 13 sidebar sections, scrolling and minimum layout, transactional Save/Discard, shortcuts, numeric migration and validation, language choices, recent history and confirmed deletion, and live English/Russian switching")
