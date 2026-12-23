import AppKit
import AVFoundation
import ApplicationServices
import Carbon
import IOKit.hid
import ServiceManagement

private struct SettingsText: ExpressibleByStringLiteral {
    let english: String
    let russian: String

    init(_ english: String, _ russian: String) {
        self.english = english
        self.russian = russian
    }

    init(stringLiteral value: String) { self.init(value, value) }

    func value(usesRussian: Bool) -> String { usesRussian ? russian : english }
}

private let interfaceLanguageKey = "interfaceLanguage"
private let interfaceLanguageChanged = Notification.Name("LocalSTT.InterfaceLanguageChanged")
private let sections: [(SettingsText, String)] = [
    (.init("General", "Общие"), "gearshape"), (.init("Audio", "Аудио"), "mic"), (.init("Hotkeys", "Горячие клавиши"), "keyboard"),
    (.init("Text Input", "Ввод текста"), "text.cursor"), (.init("Voice Commands", "Голосовые команды"), "waveform"),
    (.init("AI Cleanup", "Очистка с ИИ"), "sparkles"), (.init("History", "История"), "clock"),
    (.init("Performance", "Производительность"), "gauge.medium"), ("API", "network"),
    (.init("Diagnostics", "Диагностика"), "stethoscope"), (.init("Advanced", "Дополнительно"), "slider.horizontal.3"),
    (.init("Dictionary", "Словарь"), "character.book.closed"), (.init("Evaluation", "Оценка качества"), "checkmark.waveform")
]

private let modifierKeys: [(NSEvent.ModifierFlags, Int, String)] = [
    (.control, controlKey, "⌃"), (.option, optionKey, "⌥"),
    (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘")
]

private func shortcutTitle(_ shortcut: ModeShortcut?, usesRussian: Bool) -> String {
    guard let shortcut else { return usesRussian ? "Выключено" : "Off" }
    let prefix = modifierKeys.filter { shortcut.modifiers & UInt32($0.1) != 0 }.map { $0.2 }.joined()
    guard let code = shortcut.keyCode else { return prefix }
    let names = [49: "Space", 53: "Esc", 96: "F5", 36: "↩", 48: "Tab", 51: "⌫"]
    if let name = names[Int(code)] { return prefix + name }
    if let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                  windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                  isARepeat: false, keyCode: UInt16(clamping: code))?.characters(byApplyingModifiers: []),
       !key.isEmpty, key.unicodeScalars.allSatisfy({ $0.value < 0xf700 && !CharacterSet.controlCharacters.contains($0) }) {
        return prefix + key.uppercased()
    }
    return prefix + "Key \(code)"
}

private final class ShortcutRecorder: NSButton {
    weak var shortcutEvents: ModeShortcuts?
    var captured: ((ModeShortcut) -> Void)?
    var usesRussian = false { didSet { refreshTitle() } }
    private var recording = false
    private var chord: UInt32 = 0
    override var acceptsFirstResponder: Bool { true }

    @objc func beginCapture() {
        guard window?.makeFirstResponder(self) == true else { return }
        if let shortcutEvents, !shortcutEvents.beginCapture({ [weak self] in self?.accept($0) }) {
            NSSound.beep()
            return
        }
        chord = 0
        recording = true
        refreshTitle()
    }

    private func accept(_ shortcut: ModeShortcut) {
        guard recording else { return }
        finish()
        captured?(shortcut)
    }

    func finish() {
        guard recording else { return }
        shortcutEvents?.endCapture()
        recording = false
        refreshTitle()
    }

    private func refreshTitle() {
        let prompt = recording ? SettingsText("Press Shortcut…", "Нажмите клавиши…") : SettingsText("Record…", "Записать…")
        title = prompt.value(usesRussian: usesRussian)
    }

    override func resignFirstResponder() -> Bool {
        finish()
        return super.resignFirstResponder()
    }

    private func mask(_ event: NSEvent) -> UInt32 {
        UInt32(modifierKeys.reduce(0) { event.modifierFlags.contains($1.0) ? $0 | $1.1 : $0 })
    }

    override func flagsChanged(with event: NSEvent) {
        guard recording else { super.flagsChanged(with: event); return }
        let current = mask(event)
        if current == 0 && chord != 0 {
            accept(ModeShortcut(keyCode: nil, modifiers: chord))
        } else {
            chord |= current
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard recording, window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard recording else { super.keyDown(with: event); return }
        accept(ModeShortcut(keyCode: UInt32(event.keyCode), modifiers: mask(event)))
    }
}

private final class PageDocument: NSView { override var isFlipped: Bool { true } }

private final class SidebarRow: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        NSColor.controlAccentColor.withAlphaComponent(0.20).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 7, yRadius: 7).fill()
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

private final class SaveButton: NSButton {
    override func draw(_ dirtyRect: NSRect) {
        let accent = bezelColor ?? .controlAccentColor
        let fill = isHighlighted ? accent.blended(withFraction: 0.18, of: .black) ?? accent : accent
        fill.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        let rgb = fill.usingColorSpace(.sRGB) ?? .systemBlue
        func linear(_ channel: CGFloat) -> CGFloat {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
        let text = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .medium),
            .foregroundColor: luminance > 0.179 ? NSColor.black : NSColor.white
        ])
        text.draw(at: NSPoint(x: (bounds.width - text.size().width) / 2, y: (bounds.height - text.size().height) / 2))
    }
}

private final class SettingsMessage: NSTextField {
    override var stringValue: String {
        didSet { isHidden = stringValue.isEmpty }
    }
}

final class SettingsWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let defaults: UserDefaults
    private var usesRussian: Bool
    private var localizedControls = [(Bool) -> Void]()
    private let openKeyboardPane: () -> Bool
    private let historyURL: URL
    private let shortcutEvents: ModeShortcuts?
    private let applyShortcuts: (ModeShortcutSettings) throws -> Void
    private let sidebar = NSTableView()
    private let tabs = NSTabView()
    private let message = SettingsMessage(wrappingLabelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let metrics = NSTextField(wrappingLabelWithString: "")
    private let history = NSStackView()
    private lazy var dictionary = DictionaryPane(directory: historyURL.deletingLastPathComponent())
    private let review = NSStackView()
    private let footer = NSStackView()
    private let microphone = NSPopUpButton()
    private let login = NSButton()
    private let language = NSComboBox()
    private let weights = NSTextField(wrappingLabelWithString: "")
    private let releaseStatus = NSTextField(wrappingLabelWithString: "")
    private let listDefaults = [
        "allowed_models": [],
        "allowed_languages": ["auto", "en", "ru"],
        "preferred_ollama_cleanup_models": ["qwen3:4b-instruct", "qwen3:4b", "qwen3:1.7b", "qwen2.5:7b-instruct", "qwen2.5:3b-instruct"]
    ]
    private lazy var micAccess = NSButton(title: "", target: self, action: #selector(requestMicrophone))
    private lazy var axAccess = button(.init("Allow Text Input…", "Разрешить ввод текста…"), #selector(requestAccessibility))
    private var checks = [String: (NSButton, Bool)]()
    private var menus = [String: NSPopUpButton]()
    private var strings = [String: (NSTextField, String)]()
    private struct NumberField {
        let field: NSTextField
        let label: SettingsText
        let section: Int
        let range: ClosedRange<Double>
        let fallback: Double
        let integer: Bool
    }
    private var numbers = [String: NumberField]()
    private var shortcutLabels = [ShortcutMode: NSTextField]()
    private var shortcuts = ModeShortcutSettings()
    private var initialShortcuts = ModeShortcutSettings()
    private var initialValues = [String: NSObject]()

    init(defaults: UserDefaults = .standard, historyURL: URL? = nil,
         shortcutEvents: ModeShortcuts? = nil,
         openKeyboardPane: @escaping () -> Bool = {
             NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!)
         },
         applyShortcuts: @escaping (ModeShortcutSettings) throws -> Void) {
        self.shortcutEvents = shortcutEvents
        self.openKeyboardPane = openKeyboardPane
        self.defaults = defaults
        self.usesRussian = defaults.string(forKey: interfaceLanguageKey) == "ru"
        self.applyShortcuts = applyShortcuts
        self.historyURL = historyURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LocalSTT/history.jsonl")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 610),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        bindText(.init("LocalSTT Settings", "Настройки LocalSTT")) { window.title = $0 }
        window.contentMinSize = NSSize(width: 780, height: 420)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.center()
        buildWindow(window.contentView!)
        buildPages()
        for (control, _) in checks.values { control.target = self; control.action = #selector(updateFooter) }
        for menu in Array(menus.values) + [microphone] { menu.target = self; menu.action = #selector(updateFooter) }
        for field in strings.values.map({ $0.0 }) + numbers.values.map({ $0.field }) {
            NotificationCenter.default.addObserver(self, selector: #selector(updateFooter),
                                                   name: NSControl.textDidChangeNotification, object: field)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(languageChosen),
                                               name: NSComboBox.selectionDidChangeNotification, object: language)
        sidebar.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        reloadDraft()
        NotificationCenter.default.addObserver(self, selector: #selector(interfaceLanguageDidChange),
                                               name: interfaceLanguageChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(updateDiagnostics),
                                               name: UserDefaults.didChangeNotification, object: defaults)
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(devicesChanged), name: name, object: nil)
        }
    }

    required init?(coder: NSCoder) { fatalError("Use init(applyShortcuts:)") }

    private func text(_ english: String, _ russian: String) -> String { usesRussian ? russian : english }

    private func bindText(_ title: SettingsText, to update: @escaping (String) -> Void) {
        let apply: (Bool) -> Void = { update(title.value(usesRussian: $0)) }
        localizedControls.append(apply)
        apply(usesRussian)
    }

    @objc private func interfaceLanguageDidChange() {
        guard refreshInterfaceLanguage() else { return }
        reloadInterfaceLanguagePicker()
        refreshDiagnostics()
    }

    @discardableResult
    private func refreshInterfaceLanguage() -> Bool {
        let russian = defaults.string(forKey: interfaceLanguageKey) == "ru"
        guard russian != usesRussian else { return false }
        usesRussian = russian
        for apply in localizedControls { apply(russian) }
        sidebar.reloadData(forRowIndexes: IndexSet(integersIn: sections.indices),
                           columnIndexes: IndexSet(integer: 0))
        updateShortcutLabels()
        refreshDevices()
        refreshWeights()
        updateLogin()
        return true
    }

    func show() {
        interfaceLanguageDidChange()
        if window?.isVisible != true { reloadDraft() }
        refreshDiagnostics()
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    private func leaveKeyWindow() {
        (window?.firstResponder as? ShortcutRecorder)?.finish()
        shortcutEvents?.settingsWindowIsKey = false
    }

    func windowDidResignKey(_ notification: Notification) { leaveKeyWindow() }
    func windowWillClose(_ notification: Notification) { leaveKeyWindow() }

    func windowDidBecomeKey(_ notification: Notification) {
        shortcutEvents?.settingsWindowIsKey = true
        refreshDiagnostics()
    }

    private func buildWindow(_ content: NSView) {
        let rail = NSVisualEffectView()
        rail.material = .sidebar
        let logo = NSImageView()
        if let url = Bundle.main.url(forResource: "localstt", withExtension: "ico") {
            logo.image = NSImage(contentsOf: url)
        }
        logo.imageScaling = .scaleProportionallyUpOrDown
        logo.identifier = .init("upstreamIcon")
        logo.widthAnchor.constraint(equalToConstant: 38).isActive = true
        logo.heightAnchor.constraint(equalToConstant: 38).isActive = true
        let name = NSTextField(labelWithString: "LocalSTT")
        name.font = .systemFont(ofSize: 20, weight: .semibold)
        let brand = NSStackView(views: [logo, name])
        brand.spacing = 10
        let navScroll = NSScrollView()
        navScroll.drawsBackground = false
        navScroll.hasVerticalScroller = true
        navScroll.autohidesScrollers = true
        sidebar.headerView = nil
        sidebar.backgroundColor = .clear
        sidebar.style = .plain
        sidebar.selectionHighlightStyle = .regular
        sidebar.rowSizeStyle = .custom
        sidebar.rowHeight = 32
        sidebar.allowsEmptySelection = false
        sidebar.addTableColumn(NSTableColumn(identifier: .init("navigation")))
        sidebar.delegate = self
        sidebar.dataSource = self
        navScroll.documentView = sidebar
        tabs.tabViewType = .noTabsNoBorder
        let save = SaveButton(title: "", target: self, action: #selector(saveDraft))
        bindText(.init("Save", "Сохранить")) { save.title = $0 }
        save.keyEquivalent = "s"
        save.keyEquivalentModifierMask = .command
        save.bezelColor = .controlAccentColor
        if #available(macOS 26, *) { save.tintProminence = .primary }
        footer.addArrangedSubview(button(.init("Discard Changes", "Отменить изменения"), #selector(discard)))
        footer.addArrangedSubview(save)
        footer.spacing = 8
        message.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        message.textColor = .secondaryLabelColor
        message.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let divider = NSBox()
        divider.boxType = .separator
        for v in [rail, tabs, divider, footer, message] { content.addSubview(v); v.translatesAutoresizingMaskIntoConstraints = false }
        for v in [brand, navScroll] { rail.addSubview(v); v.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            rail.leadingAnchor.constraint(equalTo: content.leadingAnchor), rail.topAnchor.constraint(equalTo: content.topAnchor),
            rail.bottomAnchor.constraint(equalTo: content.bottomAnchor), rail.widthAnchor.constraint(equalToConstant: 211),
            brand.leadingAnchor.constraint(equalTo: rail.leadingAnchor, constant: 18), brand.topAnchor.constraint(equalTo: rail.topAnchor, constant: 18),
            navScroll.topAnchor.constraint(equalTo: brand.bottomAnchor, constant: 18), navScroll.leadingAnchor.constraint(equalTo: rail.leadingAnchor),
            navScroll.trailingAnchor.constraint(equalTo: rail.trailingAnchor), navScroll.bottomAnchor.constraint(equalTo: rail.bottomAnchor),
            tabs.leadingAnchor.constraint(equalTo: rail.trailingAnchor), tabs.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            tabs.topAnchor.constraint(equalTo: content.topAnchor), tabs.bottomAnchor.constraint(equalTo: divider.topAnchor),
            divider.leadingAnchor.constraint(equalTo: tabs.leadingAnchor), divider.trailingAnchor.constraint(equalTo: tabs.trailingAnchor),
            message.leadingAnchor.constraint(equalTo: tabs.leadingAnchor, constant: 20),
            message.trailingAnchor.constraint(lessThanOrEqualTo: footer.leadingAnchor, constant: -12),
            message.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            message.topAnchor.constraint(greaterThanOrEqualTo: divider.bottomAnchor, constant: 4),
            footer.trailingAnchor.constraint(equalTo: tabs.trailingAnchor, constant: -20),
            footer.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 10), footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10)
        ])
    }

    func numberOfRows(in tableView: NSTableView) -> Int { sections.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { SidebarRow() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let (title, symbol) = sections[row]
        let image = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        image.contentTintColor = .controlAccentColor
        image.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let cell = NSStackView(views: [image, NSTextField(labelWithString: title.value(usesRussian: usesRussian)), NSView()])
        cell.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 4)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if tabs.tabViewItems.indices.contains(sidebar.selectedRow) {
            tabs.selectTabViewItem(at: sidebar.selectedRow)
            let host = tabs.selectedTabViewItem?.view
            host?.subviews.compactMap { $0 as? NSScrollView }.first?.documentView?.scroll(.zero)
            if sidebar.selectedRow == 11 { dictionary.refresh(russian: usesRussian) }
            if sidebar.selectedRow == 12 { refreshEvaluation() }
            if sidebar.selectedRow == 0 { refreshLanguageChoices() }
            if sidebar.selectedRow == 10 { refreshWeights() }
        }
    }

    private func refreshWeights() {
        let path = strings["model"]?.0.stringValue ?? ""
        let file = (path as NSString).lastPathComponent
        weights.stringValue = file.isEmpty ? text("Choose a model file in General.", "Выберите файл весов в разделе «Общие».") :
            text("Model file: ", "Файл весов: ") + file + text("\nThe selected GGML model determines the format and quantization.", "\nФормат и квантование определяются выбранными весами GGML.")
    }

    private var pageBody = NSStackView()

    private func group() -> NSStackView {
        let box = NSBox()
        box.boxType = .custom
        box.cornerRadius = 11
        box.borderWidth = 1
        box.borderColor = .separatorColor.withAlphaComponent(0.32)
        box.fillColor = .controlBackgroundColor
        box.contentViewMargins = .zero
        fullWidth(pageBody, box)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        let host = box.contentView!
        host.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: host.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -16)
        ])
        return stack
    }

    private func page() -> NSStackView {
        let title = sections[tabs.numberOfTabViewItems].0
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let doc = PageDocument()
        doc.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = doc
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        doc.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 3),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -24),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -24)
        ])
        let heading = NSTextField(labelWithString: "")
        bindText(title) { heading.stringValue = $0 }
        heading.font = .systemFont(ofSize: 25, weight: .bold)
        let badge = NSBox()
        badge.boxType = .custom
        badge.borderWidth = 0
        badge.cornerRadius = 10
        badge.fillColor = .controlAccentColor.withAlphaComponent(0.14)
        let glyph = NSImageView(image: NSImage(systemSymbolName: sections[tabs.numberOfTabViewItems].1,
                                               accessibilityDescription: nil) ?? NSImage())
        glyph.symbolConfiguration = .init(pointSize: 20, weight: .medium)
        glyph.contentTintColor = .controlAccentColor
        badge.contentView!.addSubview(glyph)
        glyph.translatesAutoresizingMaskIntoConstraints = false
        let header = NSStackView(views: [badge, heading])
        header.spacing = 12
        let host = NSView()
        for v in [header, scroll] { host.addSubview(v); v.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            badge.widthAnchor.constraint(equalToConstant: 40), badge.heightAnchor.constraint(equalToConstant: 40),
            glyph.centerXAnchor.constraint(equalTo: badge.centerXAnchor), glyph.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            header.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 24),
            header.topAnchor.constraint(equalTo: host.topAnchor, constant: 18),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 16),
            scroll.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: host.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: host.trailingAnchor)
        ])
        let item = NSTabViewItem(identifier: title.english)
        bindText(title) { item.label = $0 }
        item.view = host
        tabs.addTabViewItem(item)
        pageBody = stack
        return group()
    }

    private func row(_ stack: NSStackView, _ title: SettingsText, _ controls: NSView...) {
        let label = NSTextField(wrappingLabelWithString: "")
        bindText(title) { label.stringValue = $0 }
        label.widthAnchor.constraint(equalToConstant: 172).isActive = true
        let line = NSStackView(views: [label] + controls)
        line.alignment = .centerY
        line.spacing = 8
        stack.addArrangedSubview(line)
        line.trailingAnchor.constraint(lessThanOrEqualTo: stack.trailingAnchor).isActive = true
    }

    private func note(_ stack: NSStackView, _ text: SettingsText) {
        let label = NSTextField(wrappingLabelWithString: "")
        bindText(text) { label.stringValue = $0 }
        label.textColor = .secondaryLabelColor
        label.font = .systemFont(ofSize: 12)
        fullWidth(stack, label)
    }

    private func fullWidth(_ stack: NSStackView, _ view: NSView) {
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func button(_ title: SettingsText, _ action: Selector) -> NSButton {
        let control = NSButton(title: "", target: self, action: action)
        bindText(title) { control.title = $0 }
        return control
    }

    private func check(_ stack: NSStackView, _ title: SettingsText, _ key: String, _ fallback: Bool) {
        let control = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        bindText(title) { control.title = $0 }
        control.identifier = .init(key)
        checks[key] = (control, fallback)
        stack.addArrangedSubview(control)
    }

    private func menu(_ stack: NSStackView, _ title: SettingsText, _ key: String, _ options: [(String, SettingsText)]) {
        let control = NSPopUpButton()
        for (value, label) in options {
            control.addItem(withTitle: label.english)
            if let item = control.lastItem {
                item.representedObject = value
                bindText(label) { item.title = $0 }
            }
        }
        control.identifier = .init(key)
        menus[key] = control
        row(stack, title, control)
    }

    private func number(_ stack: NSStackView, _ title: SettingsText, _ key: String, _ fallback: Double,
                        _ range: ClosedRange<Double>, integer: Bool = false) {
        let field = NSTextField()
        field.identifier = .init(key)
        bindText(title) { field.setAccessibilityLabel($0) }
        field.widthAnchor.constraint(equalToConstant: 96).isActive = true
        numbers[key] = NumberField(field: field, label: title, section: tabs.numberOfTabViewItems - 1,
                                   range: range, fallback: fallback, integer: integer)
        row(stack, title, field)
    }

    private func entry(_ stack: NSStackView, _ title: SettingsText, _ key: String, _ fallback: String = "", file: Bool = false) {
        let field = NSTextField()
        field.identifier = .init(key)
        bindText(title) { field.setAccessibilityLabel($0) }
        field.lineBreakMode = file ? .byTruncatingMiddle : .byTruncatingTail
        strings[key] = (field, fallback)
        if file {
            let picker = button(.init("Browse…", "Обзор…"), #selector(pickPath))
            picker.identifier = .init(key)
            row(stack, title, field, picker)
        } else { row(stack, title, field) }
        field.superview?.trailingAnchor.constraint(equalTo: stack.trailingAnchor).isActive = true
    }

    private func buildPages() {
        let interface = page()
        menu(interface, .init("Interface Language", "Язык интерфейса"), interfaceLanguageKey,
             [("en", "English"), ("ru", "Русский")])
        var general = group()
        entry(general, .init("Model File", "Файл модели"), "model", file: true)
        general.addArrangedSubview(button(.init("Models in This Folder…", "Модели в этой папке…"), #selector(selectInstalledModel(_:))))
        entry(general, .init("Live Model", "Модель при диктовке"), "live_model", file: true)
        note(general, .init("Leave blank to use the same model for live and final text.", "Оставьте поле пустым, чтобы использовать основную модель и во время речи."))
        language.identifier = .init("language")
        language.isEditable = true
        language.completes = true
        language.widthAnchor.constraint(equalToConstant: 160).isActive = true
        row(general, .init("Speech Language", "Язык речи"), language)
        strings["language"] = (language, "auto")
        number(general, .init("Beam Width", "Ширина луча"), "beamSize", 5, 1...32, integer: true)
        check(general, .init("Filter Silence (VAD)", "Фильтровать тишину (VAD)"), "vad_filter", true)
        general = group()
        check(general, .init("Check GitHub for Updates", "Проверять обновления на GitHub"), "update_check_enabled", true)
        general.addArrangedSubview(button(.init("Check for Updates Now", "Проверить обновления сейчас"), #selector(checkRelease)))
        fullWidth(general, releaseStatus)
        login.setButtonType(.switch)
        login.target = self
        login.action = #selector(toggleLogin)
        general.addArrangedSubview(login)
        note(general, .init("Changes to launch at login take effect immediately in System Settings.", "Автозапуск изменяется сразу в системных настройках входа."))



        var audio = page()
        microphone.identifier = .init("microphoneUID")
        microphone.widthAnchor.constraint(lessThanOrEqualToConstant: 270).isActive = true
        row(audio, .init("Microphone", "Микрофон"), microphone)
        let format = NSTextField(labelWithString: "")
        bindText(.init("16,000 Hz · mono", "16 000 Гц · моно")) { format.stringValue = $0 }
        row(audio, .init("Whisper Audio Format", "Формат для Whisper"), format)
        audio = group()
        number(audio, .init("Peak Normalization", "Нормализация пика"), "input_normalize_peak", 0.35, 0...1)
        number(audio, .init("Maximum Gain", "Предел усиления"), "input_max_gain", 25, 1...100)
        note(audio, .init("Set the peak to 0 to turn off normalization.", "Значение пика 0 отключает нормализацию."))

        var keys = page()
        let shortcutTitles: [(ShortcutMode, SettingsText)] = [
            (.dictation, .init("Dictation", "Диктовка")), (.cleanup, .init("Dictation with AI Cleanup", "Диктовка с очисткой")),
            (.command, .init("Voice Command", "Голосовая команда")), (.cancel, .init("Cancel Recording", "Отмена записи"))
        ]
        for (mode, title) in shortcutTitles {
            let label = NSTextField(labelWithString: "")
            label.widthAnchor.constraint(equalToConstant: 80).isActive = true
            label.lineBreakMode = .byTruncatingTail
            shortcutLabels[mode] = label
            let capture = ShortcutRecorder(title: "", target: nil, action: #selector(ShortcutRecorder.beginCapture))
            capture.target = capture
            capture.shortcutEvents = shortcutEvents
            let updateRecorder: (Bool) -> Void = { russian in
                capture.usesRussian = russian
                capture.setAccessibilityLabel(russian ? "Записать сочетание: " + title.russian : "Record shortcut: " + title.english)
            }
            localizedControls.append(updateRecorder)
            updateRecorder(usesRussian)
            capture.captured = { [weak self] binding in self?.setShortcut(binding, mode) }
            let clear = button(.init("Clear", "Сбросить"), #selector(clearShortcut))
            clear.identifier = .init(mode.rawValue)
            bindText(.init("Clear shortcut: " + title.english, "Сбросить сочетание: " + title.russian)) {
                clear.setAccessibilityLabel($0)
            }
            row(keys, title, label, capture, clear)
        }
        keys.addArrangedSubview(NSStackView(views: [button(.init("Use F5 for Dictation", "F5 для диктовки"), #selector(useF5)),
                                                     button(.init("macOS Keyboard Settings…", "Клавиатура macOS…"), #selector(openKeyboardSettings))]))
        note(keys, .init("For a modifier-only shortcut, press and release the modifiers together. F5 may also start Apple Dictation. You can change Apple’s shortcut in System Settings → Keyboard.", "Для сочетания только из модификаторов нажмите и отпустите их вместе. F5 также может запускать Диктовку Apple. Её сочетание меняется в Системных настройках → Клавиатура."))
        keys = group()
        number(keys, .init("Hold Threshold (s)", "Порог удержания, с"), "hotkey_tap_seconds", 0.45, 0.1...3)
        number(keys, .init("Shortcut Grace Period (s)", "Ожидание сочетания, с"), "hotkey_mode_grace_seconds", 0.2, 0...1)

        var delivery = page()
        menu(delivery, .init("Input Method", "Способ ввода"), "deliveryMode", [("typewrite", .init("Type as Keystrokes", "Ввод с клавиатуры")), ("paste", .init("Paste with ⌘V", "Вставка через ⌘V")), ("ax", "Accessibility (AX)")])
        number(delivery, .init("Typing Interval (s)", "Интервал печати, с"), "typewrite_interval_seconds", 0.001, 0...1)
        note(delivery, .init("A shorter interval types faster. Set it to 0 to remove the delay.", "Меньший интервал ускоряет печать. При значении 0 текст вводится без искусственной паузы."))
        number(delivery, .init("Clipboard Restore Delay (s)", "Возврат буфера, с"), "paste_restore_delay_seconds", 0.8, 0...10)
        delivery = group()
        check(delivery, .init("Keep Transcript on Clipboard", "Оставлять результат в буфере обмена"), "copyToClipboard", false)
        check(delivery, .init("Insert Text While Dictating", "Вводить текст во время диктовки"), "live_dictation", false)

        var commands = page()
        check(commands, .init("Enable Voice Commands", "Включить голосовые команды"), "commandsEnabled", true)
        supportFile(commands, .init("Open commands.json", "Открыть commands.json"), "commands.json")
        supportFile(commands, .init("Open Command History", "Открыть журнал команд"), "command-history.jsonl")
        commands = group()
        check(commands, .init("Stop Recording When a Command Is Recognized", "Останавливать запись при распознавании команды"), "command_auto_stop", true)
        number(commands, .init("Check Interval (s)", "Интервал проверки, с"), "command_poll_seconds", 0.9, 0.2...10)
        number(commands, .init("Recording Limit (s)", "Предел записи, с"), "command_listen_timeout_seconds", 15, 1...300)
        number(commands, .init("Silence Timeout (s)", "Ожидание тишины, с"), "command_silence_timeout_seconds", 2.5, 0.2...60)
        number(commands, .init("Silence After Speech (s)", "Тишина после фразы, с"), "command_capture_silence_seconds", 0.9, 0.1...10)
        number(commands, .init("Minimum Audio Duration (s)", "Минимум аудио, с"), "command_min_audio_seconds", 0.7, 0.1...10)
        number(commands, .init("Silence Threshold (RMS)", "Порог тишины (RMS)"), "command_silence_rms", 0.008, 0.00001...1)

        var cleanup = page()
        entry(cleanup, .init("Ollama Model", "Модель Ollama"), "ollamaModel")
        note(cleanup, .init("Leave this field blank to choose a model automatically.", "Оставьте поле пустым для автоматического выбора модели."))
        entry(cleanup, .init("Ollama Address", "Адрес Ollama"), "ollamaBaseURL", "http://127.0.0.1:11434")
        number(cleanup, .init("Request Timeout (s)", "Тайм-аут запроса, с"), "ollamaTimeoutSeconds", 20, 1...600)
        cleanup.addArrangedSubview(NSStackView(views: [
            button(.init("Installed Models…", "Установленные модели…"), #selector(listModels(_:))),
            button(.init("Download Model", "Скачать модель"), #selector(downloadModel(_:)))
        ]))
        cleanup = group()
        supportFile(cleanup, .init("Open Cleanup Prompt", "Открыть инструкции очистки"), "cleanup-prompt.txt")

        let records = page()
        check(records, .init("Save Dictation History", "Сохранять историю диктовок"), "historyEnabled", false)
        menu(records, .init("Keep History For", "Срок хранения"), "history_keep",
             [("7d", .init("7 days", "7 дней")), ("1d", .init("1 day", "1 день")), ("3d", .init("3 days", "3 дня")),
              ("14d", .init("14 days", "14 дней")), ("30d", .init("30 days", "30 дней")), ("forever", .init("Forever", "Бессрочно"))])
        note(records, .init("Older entries are deleted automatically when history is enabled.", "При включённой истории старые записи удаляются автоматически."))
        records.addArrangedSubview(NSStackView(views: [button(.init("Show Recent Transcripts", "Показать последние записи"), #selector(showHistory)),
                                                       button(.init("Clear History…", "Очистить…"), #selector(clearHistory))]))
        supportFile(records, .init("Open history.jsonl", "Открыть history.jsonl"), "history.jsonl")
        history.identifier = .init("recentHistory")
        history.orientation = .vertical
        history.alignment = .leading
        fullWidth(records, history)

        let performance = page()
        check(performance, .init("Track Performance", "Измерять производительность"), "performanceTracking", true)
        fullWidth(performance, metrics)
        performance.addArrangedSubview(button(.init("Refresh Metrics", "Обновить показатели"), #selector(updateDiagnostics)))

        let api = page()
        entry(api, .init("Server Address", "Адрес сервера"), "api_host", "127.0.0.1")
        number(api, .init("Port", "Порт"), "api_port", 7777, 1...65535, integer: true)
        note(api, .init("Restart LocalSTT to apply changes to the address or port.", "Адрес и порт применяются после перезапуска приложения."))
        note(api, "POST /v1/audio/transcriptions\nGET /health\nGET /metrics")

        let health = page()
        fullWidth(health, status)
        health.addArrangedSubview(NSStackView(views: [micAccess, axAccess]))
        note(health, .init("If Accessibility is on but access is denied, remove the LocalSTT entry and add this copy again.", "Если переключатель включён, а доступа нет, удалите запись LocalSTT и добавьте эту копию заново."))
        let path = NSTextField(wrappingLabelWithString: Bundle.main.bundlePath)
        path.isSelectable = true
        path.lineBreakMode = .byCharWrapping
        fullWidth(health, path)
        health.addArrangedSubview(button(.init("Show App in Finder", "Показать в Finder"), #selector(revealApplication)))
        health.addArrangedSubview(button(.init("Refresh Diagnostics", "Обновить диагностику"), #selector(updateDiagnostics)))

        var advanced = page()
        row(advanced, .init("Engine", "Движок"), NSTextField(labelWithString: "whisper.cpp"))
        note(advanced, .init("The macOS build uses whisper.cpp. CTranslate2 and its compute types are unavailable.", "CTranslate2 и выбор типа вычислений для него недоступны в macOS-сборке."))
        fullWidth(advanced, weights)
        advanced = group()
        entry(advanced, .init("Whisper Model Filter", "Фильтр моделей Whisper"), "allowed_models")
        note(advanced, .init("Leave the filter blank to show all installed models. To filter the list, enter model names separated by commas.", "Пустой фильтр показывает все установленные веса. Для отбора укажите имена моделей через запятую."))
        entry(advanced, .init("Whisper Language Codes", "Коды языков Whisper"), "allowed_languages")
        note(advanced, .init("Auto detects only the listed languages. Use auto alone for all languages.", "Автоопределение ограничено этим списком. Оставьте только auto для всех языков."))
        entry(advanced, .init("Preferred Ollama Models", "Приоритет моделей Ollama"), "preferred_ollama_cleanup_models")
        note(advanced, .init("Separate model names with commas. Put your preferred cleanup model first.", "Перечислите значения через запятую. Первой укажите предпочтительную модель очистки."))
        advanced = group()
        menu(advanced, .init("Device", "Устройство"), "device", [("metal", "Metal"), ("cpu", "CPU")])
        number(advanced, .init("CPU Threads", "Потоки CPU"), "threads", 4, 1...Double(max(64, ProcessInfo.processInfo.activeProcessorCount)), integer: true)
        entry(advanced, "whisper-cli", "cli", file: true)
        entry(advanced, .init("VAD Model", "Модель VAD"), "native_vad_path", file: true)

        let terms = page()
        check(terms, .init("Update Terms Daily from History", "Ежедневно обновлять словарь из истории"), "dictionary_auto_update", false)
        note(terms, .init("Requires history. Looks for recurring names in the last seven days. Removing a term blocks automatic re-addition.", "Нужна история. Поиск частых имён идёт за последние семь дней. Удалённые термины повторно не добавляются автоматически."))
        supportFile(terms, .init("Edit Dictionary", "Редактировать словарь"), "dictionary.json")
        fullWidth(terms, dictionary)

        let evaluation = page()
        check(evaluation, .init("Keep Recordings for Evaluation", "Сохранять аудио для проверки"), "eval_recording", false)
        number(evaluation, .init("Unchecked Recordings", "Непроверенные записи"), "eval_keep", 50, 1...1000, integer: true)
        note(evaluation, .init("Audio and text stay on this Mac. The oldest unchecked recordings are removed first. Confirmed examples stay until you delete them.", "Аудио и текст хранятся на этом Mac. Сначала удаляются старые непроверенные записи. Подтверждённые примеры остаются до ручного удаления."))
        review.orientation = .vertical
        fullWidth(evaluation, review)
    }

    private func refreshEvaluation() {
        review.arrangedSubviews.forEach { $0.removeFromSuperview() }
        fullWidth(review, EvaluationPane(store: EvaluationStore(directory: historyURL.deletingLastPathComponent()), russian: usesRussian))
    }

    private func list(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private func refreshLanguageChoices() {
        let current = language.stringValue
        language.removeAllItems()
        language.addItems(withObjectValues: list(strings["allowed_languages"]?.0.stringValue ?? "auto,en,ru"))
        language.stringValue = current
    }

    @objc private func checkRelease() {
        message.stringValue = text("Update check requested.", "Запрошена проверка обновлений.")
        NotificationCenter.default.post(name: Notification.Name("LocalSTT.CheckRelease"), object: nil)
    }

    private func updateShortcutLabels() {
        for mode in ShortcutMode.allCases {
            shortcutLabels[mode]?.stringValue = shortcutTitle(shortcuts[mode], usesRussian: usesRussian)
        }
    }

    private func reloadInterfaceLanguagePicker() {
        let code = usesRussian ? "ru" : "en"
        let picker = menus[interfaceLanguageKey]
        if let picker { picker.selectItem(at: picker.indexOfItem(withRepresentedObject: code)) }
        initialValues[interfaceLanguageKey] = code as NSString
    }

    private func reloadDraft() {
        initialValues.removeAll()
        shortcuts = ModeShortcutSettings.saved(in: defaults)
        initialShortcuts = shortcuts
        updateShortcutLabels()
        for (key, (field, fallback)) in strings {
            field.stringValue = RuntimeFile(rawValue: key).map { RuntimePaths().path($0, in: defaults) }
                ?? defaults.string(forKey: key) ?? fallback
            field.toolTip = field.stringValue
            initialValues[key] = field.stringValue as NSString
        }
        for (key, fallback) in listDefaults {
            let items = defaults.stringArray(forKey: key) ?? defaults.string(forKey: key).map(list) ?? fallback
            strings[key]?.0.stringValue = items.joined(separator: ", ")
            initialValues[key] = key == "preferred_ollama_cleanup_models" ? items.joined(separator: ", ") as NSString : items as NSArray
        }
        refreshLanguageChoices()
        refreshWeights()
        for (key, (control, fallback)) in checks {
            let value = defaults.object(forKey: key) as? Bool ?? fallback
            control.state = value ? .on : .off
            initialValues[key] = NSNumber(value: value)
        }
        for (key, menu) in menus {
            let index = menu.indexOfItem(withRepresentedObject: defaults.string(forKey: key) ?? "")
            menu.selectItem(at: max(0, index))
            initialValues[key] = menu.selectedItem?.representedObject as? NSString
        }
        reloadInterfaceLanguagePicker()
        let timing = DeliveryTiming(defaults)
        for (key, number) in numbers {
            let value: Double
            switch key {
            case "hotkey_tap_seconds": value = shortcuts.tapThreshold
            case "hotkey_mode_grace_seconds": value = shortcuts.hotkeyGrace
            case "typewrite_interval_seconds": value = timing.interval
            case "paste_restore_delay_seconds": value = timing.restoreDelay
            default: value = defaults.object(forKey: key) as? Double ?? number.fallback
            }
            number.field.stringValue = NSNumber(value: value).stringValue
            if number.integer { number.field.stringValue = String(NSNumber(value: value).intValue) }
            initialValues[key] = NSNumber(value: value)
        }
        let uid = defaults.string(forKey: "microphoneUID") ?? ""
        initialValues["microphoneUID"] = uid as NSString
        refreshDevices(uid)
        updateLogin()
        history.arrangedSubviews.forEach { $0.removeFromSuperview() }
        recent.removeAll()
        if sidebar.selectedRow == 11 { dictionary.refresh(russian: usesRussian) }
        if sidebar.selectedRow == 12 { refreshEvaluation() }
        updateFooter()
        message.stringValue = ""
    }

    @objc private func languageChosen() {
        DispatchQueue.main.async { [weak self] in self?.updateFooter() }
    }

    @objc private func updateFooter() {
        var changed = shortcuts != initialShortcuts
        for (key, field) in numbers {
            let input = field.field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = Double(input.replacingOccurrences(of: ",", with: "."))
            if value != (initialValues[key] as? NSNumber)?.doubleValue { changed = true }
        }
        for (key, (field, _)) in strings {
            if listDefaults[key] != nil {
                let initial = initialValues[key] as? [String] ?? list(initialValues[key] as? String ?? "")
                if list(field.stringValue) != initial { changed = true }
            } else if field.stringValue != initialValues[key] as? String { changed = true }
        }
        for (key, (control, _)) in checks where (control.state == .on) != (initialValues[key] as? NSNumber)?.boolValue { changed = true }
        for (key, menu) in menus where menu.selectedItem?.representedObject as? String != initialValues[key] as? String { changed = true }
        if microphone.selectedItem?.representedObject as? String != initialValues["microphoneUID"] as? String { changed = true }
        footer.isHidden = !changed
    }

    @objc private func discard() {
        window?.makeFirstResponder(nil)
        reloadDraft()
        message.stringValue = text("Changes discarded.", "Изменения отменены.")
    }

    @objc private func saveDraft() {
        window?.makeFirstResponder(nil)
        var values = [String: NSObject]()
        for (key, number) in numbers {
            let input = number.field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let value = Double(input.replacingOccurrences(of: ",", with: ".")), value.isFinite,
                  number.range.contains(value), !number.integer || value.rounded() == value else {
                sidebar.selectRowIndexes(IndexSet(integer: number.section), byExtendingSelection: false)
                number.field.selectText(nil)
                let bounds = number.range
                let kind = number.integer ? text("a whole number", "целое число") : text("a number", "число")
                message.stringValue = text(
                    "\(number.label.english) requires \(kind) between \(bounds.lowerBound) and \(bounds.upperBound).",
                    "«\(number.label.russian)»: введите \(kind) от \(bounds.lowerBound) до \(bounds.upperBound)."
                )
                return
            }
            switch key {
            case "hotkey_tap_seconds": shortcuts.tapThreshold = value
            case "hotkey_mode_grace_seconds": shortcuts.hotkeyGrace = value
            default: values[key] = number.integer ? NSNumber(value: Int(value)) : NSNumber(value: value)
            }
        }
        for (key, (field, _)) in strings { values[key] = field.stringValue as NSString }
        for key in listDefaults.keys {
            let items = list(strings[key]!.0.stringValue)
            values[key] = key == "preferred_ollama_cleanup_models" ? items.joined(separator: ", ") as NSString : items as NSArray
        }
        for (key, menu) in menus { values[key] = menu.selectedItem?.representedObject as? NSString }
        for (key, (check, _)) in checks { values[key] = NSNumber(value: check.state == .on) }
        values["microphoneUID"] = microphone.selectedItem?.representedObject as? NSString

        if let file = values["live_model"] as? String, !file.isEmpty, !validFile(file, key: "live_model") {
            sidebar.selectRowIndexes([0], byExtendingSelection: false)
            message.stringValue = text("Choose a readable live model or leave it blank.", "Выберите доступную модель или очистите поле.")
            return
        }
        if shortcuts != initialShortcuts {
            do { try applyShortcuts(shortcuts) }
            catch {
                sidebar.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
                message.stringValue = error.localizedDescription
                return
            }
        }
        for (key, value) in values where initialValues[key] != value {
            if let file = RuntimeFile(rawValue: key), let path = value as? String,
               path.isEmpty || path == RuntimePaths().bundled(file) { defaults.removeObject(forKey: key) }
            else if key == "microphoneUID", (value as? String) == "" { defaults.removeObject(forKey: key) }
            else { defaults.set(value, forKey: key) }
        }
        NotificationCenter.default.post(name: Notification.Name("LocalSTT.RetentionChanged"), object: nil)
        let languageChanged = refreshInterfaceLanguage()
        reloadDraft()
        refreshDiagnostics()
        message.stringValue = text("Settings saved.", "Настройки сохранены.")
        if languageChanged { NotificationCenter.default.post(name: interfaceLanguageChanged, object: nil) }
    }

    private func setShortcut(_ shortcut: ModeShortcut?, _ mode: ShortcutMode) {
        shortcuts[mode] = shortcut
        updateFooter()
        shortcutLabels[mode]?.stringValue = shortcutTitle(shortcut, usesRussian: usesRussian)
        if shortcut?.keyCode == 96 && shortcut?.modifiers == 0 { openKeyboardSettings() }
    }

    @objc private func openKeyboardSettings() {
        let opened = openKeyboardPane()
        message.stringValue = opened ? text("After configuring Apple Dictation, return here and click Save.", "После настройки Диктовки Apple вернитесь и нажмите «Сохранить».") :
            text("Open System Settings → Keyboard → Dictation.", "Откройте Системные настройки → Клавиатура → Диктовка.")
    }

    @objc private func useF5() { setShortcut(ModeShortcut(keyCode: 96, modifiers: 0), .dictation) }

    @objc private func clearShortcut(_ sender: NSButton) {
        if let key = sender.identifier?.rawValue, let mode = ShortcutMode(rawValue: key) { setShortcut(nil, mode) }
    }

    private func updateLogin() {
        if #available(macOS 13, *) {
            let state = SMAppService.mainApp.status
            login.isEnabled = Bundle.main.bundleURL.pathExtension == "app" && state != .notFound
            login.state = (state == .enabled || state == .requiresApproval) ? .on : .off
            login.title = state == .requiresApproval ? text("Launch at Login (Awaiting Approval)", "Автозапуск ожидает разрешения в macOS") : text("Launch at Login", "Запускать при входе в macOS")
        } else { login.isEnabled = false }
    }

    @objc private func toggleLogin() {
        guard #available(macOS 13, *) else { return }
        do {
            if login.state == .on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch { message.stringValue = error.localizedDescription }
        updateLogin()
    }

    @objc private func selectInstalledModel(_ sender: NSButton) {
        guard let path = strings["model"]?.0.stringValue, !path.isEmpty else {
            message.stringValue = text("Choose a model file to open its folder.", "Выберите файл модели, чтобы открыть его папку.")
            return
        }
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        let allowed = list(strings["allowed_models"]?.0.stringValue ?? "").map { $0.lowercased() }
        do {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey],
                                                                     options: [.skipsHiddenFiles])
            let menu = NSMenu()
            for file in files.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                let name = file.deletingPathExtension().lastPathComponent.lowercased()
                guard file.pathExtension.lowercased() == "bin", !name.contains("silero"), !name.contains("vad"),
                      (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let model = name.hasPrefix("ggml-") ? String(name.dropFirst(5)) : name
                guard allowed.isEmpty || allowed.contains(where: {
                    $0 == model || $0 == name || $0 == file.lastPathComponent.lowercased() || model.hasPrefix($0 + "-q")
                }) else { continue }
                let title = file.lastPathComponent + (name.contains(".en") ? text(" (English only)", " (только английский)") : "")
                let item = menu.addItem(withTitle: title, action: #selector(chooseWeight(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = file.path
                item.state = path == file.path ? .on : .off
            }
            guard !menu.items.isEmpty else { message.stringValue = text("No matching model files in this folder.", "В этой папке нет подходящих файлов весов."); return }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY), in: sender)
        } catch { message.stringValue = error.localizedDescription }
    }

    @objc private func chooseWeight(_ item: NSMenuItem) {
        if let path = item.representedObject as? String { strings["model"]?.0.stringValue = path; updateFooter() }
    }

    @objc private func pickPath(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue, let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.beginSheetModal(for: window) { response in
            if response == .OK, let url = panel.url {
                self.strings[key]?.0.stringValue = url.path
                self.strings[key]?.0.toolTip = url.path
                self.updateFooter()
            }
        }
    }

    @objc private func listModels(_ sender: NSButton) { runOllama(sender, download: false) }
    @objc private func downloadModel(_ sender: NSButton) { runOllama(sender, download: true) }

    private func runOllama(_ sender: NSButton, download: Bool) {
        guard let modelField = strings["ollamaModel"]?.0,
              let address = strings["ollamaBaseURL"]?.0.stringValue else { return }
        let name = modelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if download && name.isEmpty {
            message.stringValue = text("Enter the name of the model to download.", "Введите название модели для загрузки.")
            modelField.selectText(nil)
            return
        }
        // pullModel also saves its selection. Keep the operation isolated from the user's draft.
        let suite = "LocalSTT.Ollama." + UUID().uuidString
        guard let operation = UserDefaults(suiteName: suite) else { return }
        operation.set(address, forKey: "ollamaBaseURL")
        let modes = DictationModes(defaults: operation, directory: historyURL.deletingLastPathComponent())
        sender.isEnabled = false
        message.stringValue = download ? text("Downloading model…", "Загрузка модели…") : text("Loading installed models…", "Получение списка моделей…")
        Task { @MainActor in
            defer { sender.isEnabled = true; operation.removePersistentDomain(forName: suite) }
            do {
                if download {
                    try await modes.pullModel(name)
                    message.stringValue = text("Model downloaded: ", "Модель загружена: ") + name
                } else {
                    let models = try await modes.installedModels()
                    message.stringValue = models.isEmpty ? text("No models installed.", "Установленных моделей нет.") : ""
                    guard !models.isEmpty, sender.window?.isVisible == true else { return }
                    let menu = NSMenu()
                    for model in models {
                        let item = menu.addItem(withTitle: model, action: #selector(chooseModel(_:)), keyEquivalent: "")
                        item.target = self
                    }
                    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY), in: sender)
                }
            } catch { message.stringValue = error.localizedDescription }
        }
    }

    @objc private func chooseModel(_ item: NSMenuItem) { strings["ollamaModel"]?.0.stringValue = item.title; updateFooter() }

    private func supportFile(_ stack: NSStackView, _ title: SettingsText, _ filename: String) {
        let control = button(title, #selector(openSupportFile))
        control.identifier = .init(filename)
        stack.addArrangedSubview(control)
    }

    @objc private func openSupportFile(_ sender: NSButton) {
        guard let filename = sender.identifier?.rawValue else { return }
        let url = historyURL.deletingLastPathComponent().appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: url.path),
              let editor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") else {
            message.stringValue = text("File unavailable: \(filename)", "Файл недоступен: \(filename)")
            return
        }
        NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: .init()) { _, error in
            if let error { DispatchQueue.main.async { self.message.stringValue = error.localizedDescription } }
        }
    }

    private var recent = [TranscriptHistory.Entry]()

    @objc private func copyEntry(_ sender: AnyObject) {
        let index = (sender as? NSButton)?.tag ?? (sender as? NSMenuItem)?.tag ?? -1
        guard recent.indices.contains(index) else { return }
        let board = NSPasteboard.general
        board.clearContents()
        if board.setString(recent[index].text, forType: .string) {
            message.stringValue = text("Copied.", "Скопировано.")
        }
    }

    @objc private func showHistory() {
        history.arrangedSubviews.forEach { $0.removeFromSuperview() }
        do {
            recent = try TranscriptHistory(url: historyURL).recent()
            for (index, entry) in recent.enumerated() {
                let stamp = NSTextField(labelWithString: entry.ts ?? "")
                stamp.textColor = .secondaryLabelColor
                let copy = NSButton(title: text("Copy", "Скопировать"), target: self, action: #selector(copyEntry(_:)))
                copy.tag = index
                history.addArrangedSubview(NSStackView(views: [stamp, copy]))
                let body = NSTextField(wrappingLabelWithString: entry.text)
                body.lineBreakMode = .byCharWrapping
                let menu = NSMenu()
                let action = menu.addItem(withTitle: copy.title, action: #selector(copyEntry(_:)), keyEquivalent: "")
                action.target = self
                action.tag = index
                body.menu = menu
                fullWidth(history, body)
            }
            if recent.isEmpty { history.addArrangedSubview(NSTextField(labelWithString: text("No saved transcripts.", "Сохранённых записей нет."))) }
        } catch { message.stringValue = error.localizedDescription }
    }

    @objc private func clearHistory() {
        guard let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = text("Delete all saved transcripts?", "Удалить все сохранённые диктовки?")
        alert.informativeText = text("Deleting your dictation history is permanent.", "Восстановить историю после удаления нельзя.")
        alert.addButton(withTitle: text("Cancel", "Отмена"))
        alert.addButton(withTitle: text("Delete", "Удалить")).hasDestructiveAction = true
        alert.beginSheetModal(for: window) { response in
            guard response == .alertSecondButtonReturn else { return }
            do {
                if FileManager.default.fileExists(atPath: self.historyURL.path) {
                    try FileManager.default.removeItem(at: self.historyURL)
                }
                self.showHistory()
            } catch { self.message.stringValue = error.localizedDescription }
        }
    }

    private func validFile(_ path: String, key: String) -> Bool {
        let fm = FileManager.default
        var directory: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &directory), !directory.boolValue else { return false }
        return key == "cli" ? fm.isExecutableFile(atPath: path) : fm.isReadableFile(atPath: path)
    }

    @objc private func devicesChanged() { DispatchQueue.main.async { self.refreshDevices() } }

    private func refreshDevices(_ draftUID: String? = nil) {
        let uid = draftUID ?? microphone.selectedItem?.representedObject as? String ?? ""
        microphone.removeAllItems()
        func add(_ name: String, _ uid: String) {
            let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            item.representedObject = uid
            microphone.menu?.addItem(item)
        }
        add(text("System Default", "Системный по умолчанию"), "")
        let types: [AVCaptureDevice.DeviceType]
        if #available(macOS 14, *) { types = [.microphone, .external] }
        else { types = [.builtInMicrophone, .externalUnknown] }
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .audio, position: .unspecified)
        for device in discovery.devices { add(device.localizedName, device.uniqueID) }
        if microphone.indexOfItem(withRepresentedObject: uid) < 0 { add(text("Unavailable: \(uid)", "Недоступен: \(uid)"), uid) }
        microphone.selectItem(at: microphone.indexOfItem(withRepresentedObject: uid))
        microphone.toolTip = uid.isEmpty ? nil : uid
    }

    @objc private func updateDiagnostics() { DispatchQueue.main.async { self.refreshDiagnostics() } }

    @objc private func revealApplication() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    @objc private func requestAccessibility() {
        Self.openInputAccess()
        refreshDiagnostics()
    }

    static func openInputAccess() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        if let pane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(pane)
        }
    }

    @objc private func requestMicrophone() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                DispatchQueue.main.async {
                    self?.refreshDevices()
                    self?.refreshDiagnostics()
                }
            }
        case .denied:
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                NSWorkspace.shared.open(url)
            }
        default: refreshDiagnostics()
        }
    }

    private func refreshDiagnostics() {
        let installed = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        var release = "LocalSTT " + installed
        if let latest = defaults.string(forKey: "newRelease") { release += text(" · Update available: ", " · Доступна версия ") + latest }
        if let last = defaults.object(forKey: "lastReleaseCheck") as? Double {
            release += text(" · Last checked ", " · Проверено ") + DateFormatter.localizedString(from: Date(timeIntervalSince1970: last),
                                                                       dateStyle: .short, timeStyle: .short)
        }
        releaseStatus.stringValue = release
        let mic: String
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: mic = text("Allowed", "разрешён")
        case .denied: mic = text("Denied", "доступ запрещён")
        case .restricted: mic = text("Restricted", "доступ ограничен")
        case .notDetermined: mic = text("Not requested", "доступ ещё не запрошен")
        @unknown default: mic = text("Unknown", "неизвестно")
        }
        let authorization = AVCaptureDevice.authorizationStatus(for: .audio)
        micAccess.isEnabled = authorization == .notDetermined || authorization == .denied
        micAccess.title = authorization == .denied ? text("Open Microphone Settings…", "Настроить микрофон…") : text("Allow Microphone…", "Разрешить микрофон…")
        axAccess.isEnabled = !AXIsProcessTrusted()
        let hid: String
        switch IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) {
        case kIOHIDAccessTypeGranted: hid = text("Allowed", "разрешён")
        case kIOHIDAccessTypeDenied: hid = text("Denied", "доступ запрещён")
        default: hid = text("Unknown", "доступ не определён")
        }
        let accessibility = AXIsProcessTrusted() ? text("Allowed", "разрешён") : text("Not allowed", "нет доступа")
        let cli = validFile(RuntimePaths().path(.cli, in: defaults), key: "cli")
            ? text("Executable available", "исполняемый файл доступен")
            : text("Check the path and permissions", "проверьте путь и права")
        let model = validFile(RuntimePaths().path(.model, in: defaults), key: "model")
            ? text("File readable", "файл доступен для чтения")
            : text("Choose a readable model file", "выберите доступный файл")
        status.stringValue = [
            text("Microphone: \(mic)", "Микрофон: \(mic)"),
            text("Accessibility: \(accessibility)", "Универсальный доступ: \(accessibility)"),
            text("Input Monitoring: \(hid)", "Мониторинг ввода: \(hid)"),
            "whisper-cli: \(cli)",
            text("Model: \(model)", "Модель: \(model)")
        ].joined(separator: "\n")
        func duration(_ key: String) -> String {
            guard let seconds = (defaults.object(forKey: key) as? NSNumber)?.doubleValue,
                  seconds.isFinite, seconds >= 0 else { return text("No data", "нет данных") }
            return String(format: text("%.2f s", "%.2f с"), seconds)
        }
        let recordingTime = duration("lastAudioSeconds")
        let recognitionTime = duration("lastRecognitionSeconds")
        let cleanupTime = duration("lastCleanupSeconds")
        metrics.stringValue = [
            text("Last recording: \(recordingTime)", "Последняя запись: \(recordingTime)"),
            text("Transcription: \(recognitionTime)", "Распознавание: \(recognitionTime)"),
            text("AI cleanup: \(cleanupTime)", "Очистка: \(cleanupTime)")
        ].joined(separator: "\n")
        if let error = defaults.string(forKey: "lastCleanupError") { metrics.stringValue += text("\nAI cleanup error: ", "\nОшибка очистки: ") + error }

    }
}
