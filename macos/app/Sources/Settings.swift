import AppKit
import AVFoundation
import ApplicationServices
import Carbon
import IOKit.hid
import ServiceManagement

private let sections = [
    ("Общие", "gearshape"), ("Аудио", "mic"), ("Горячие клавиши", "keyboard"),
    ("Ввод текста", "text.cursor"), ("Голосовые команды", "waveform"),
    ("Очистка с ИИ", "sparkles"), ("История", "clock"),
    ("Производительность", "gauge.medium"), ("API", "network"),
    ("Диагностика", "stethoscope"), ("Дополнительно", "slider.horizontal.3")
]

private let modifierKeys: [(NSEvent.ModifierFlags, Int, String)] = [
    (.control, controlKey, "⌃"), (.option, optionKey, "⌥"),
    (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘")
]

private func shortcutTitle(_ shortcut: ModeShortcut?) -> String {
    guard let shortcut else { return "Выключено" }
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
        title = "Нажмите клавиши…"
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
        title = "Записать…"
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
    private let openKeyboardPane: () -> Bool
    private let historyURL: URL
    private let shortcutEvents: ModeShortcuts?
    private let applyShortcuts: (ModeShortcutSettings) throws -> Void
    private let sidebar = NSTableView()
    private let tabs = NSTabView()
    private let message = SettingsMessage(wrappingLabelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let metrics = NSTextField(wrappingLabelWithString: "")
    private let history = NSTextField(wrappingLabelWithString: "")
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
    private lazy var micAccess = button("Разрешить микрофон…", #selector(requestMicrophone))
    private lazy var axAccess = button("Разрешить ввод текста…", #selector(requestAccessibility))
    private var checks = [String: (NSButton, Bool)]()
    private var menus = [String: NSPopUpButton]()
    private var strings = [String: (NSTextField, String)]()
    private struct NumberField {
        let field: NSTextField
        let label: String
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
        self.applyShortcuts = applyShortcuts
        self.historyURL = historyURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LocalSTT/history.jsonl")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 610),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Настройки LocalSTT"
        window.contentMinSize = NSSize(width: 780, height: 420)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.center()
        buildWindow(window.contentView!)
        buildPages()
        sidebar.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        reloadDraft()
        NotificationCenter.default.addObserver(self, selector: #selector(updateDiagnostics),
                                               name: UserDefaults.didChangeNotification, object: defaults)
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(devicesChanged), name: name, object: nil)
        }
    }

    required init?(coder: NSCoder) { fatalError("Use init(applyShortcuts:)") }

    func show() {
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
        let save = SaveButton(title: "Сохранить", target: self, action: #selector(saveDraft))
        save.keyEquivalent = "s"
        save.keyEquivalentModifierMask = .command
        save.bezelColor = .controlAccentColor
        if #available(macOS 26, *) { save.tintProminence = .primary }
        let footer = NSStackView(views: [button("Отменить изменения", #selector(discard)), save])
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
        let cell = NSStackView(views: [image, NSTextField(labelWithString: title), NSView()])
        cell.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 4)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if tabs.tabViewItems.indices.contains(sidebar.selectedRow) {
            tabs.selectTabViewItem(at: sidebar.selectedRow)
            if sidebar.selectedRow == 0 { refreshLanguageChoices() }
            if sidebar.selectedRow == 10 { refreshWeights() }
        }
    }

    private func refreshWeights() {
        let path = strings["model"]?.0.stringValue ?? ""
        let file = (path as NSString).lastPathComponent
        weights.stringValue = file.isEmpty ? "Выберите файл весов в разделе «Общие»." :
            "Файл весов: " + file + "\nФормат и квантование определяются выбранными весами GGML."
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
        let heading = NSTextField(labelWithString: title)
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
        let item = NSTabViewItem(identifier: title)
        item.label = title
        item.view = host
        tabs.addTabViewItem(item)
        pageBody = stack
        return group()
    }

    private func row(_ stack: NSStackView, _ title: String, _ controls: NSView...) {
        let label = NSTextField(wrappingLabelWithString: title)
        label.widthAnchor.constraint(equalToConstant: 172).isActive = true
        let line = NSStackView(views: [label] + controls)
        line.alignment = .centerY
        line.spacing = 8
        stack.addArrangedSubview(line)
        line.trailingAnchor.constraint(lessThanOrEqualTo: stack.trailingAnchor).isActive = true
    }

    private func note(_ stack: NSStackView, _ text: String) {
        let label = NSTextField(wrappingLabelWithString: text)
        label.textColor = .secondaryLabelColor
        label.font = .systemFont(ofSize: 12)
        fullWidth(stack, label)
    }

    private func fullWidth(_ stack: NSStackView, _ view: NSView) {
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        NSButton(title: title, target: self, action: action)
    }

    private func check(_ stack: NSStackView, _ title: String, _ key: String, _ fallback: Bool) {
        let control = NSButton(checkboxWithTitle: title, target: nil, action: nil)
        control.identifier = .init(key)
        checks[key] = (control, fallback)
        stack.addArrangedSubview(control)
    }

    private func menu(_ stack: NSStackView, _ title: String, _ key: String, _ options: [(String, String)]) {
        let control = NSPopUpButton()
        for (value, label) in options {
            control.addItem(withTitle: label)
            control.lastItem?.representedObject = value
        }
        control.identifier = .init(key)
        menus[key] = control
        row(stack, title, control)
    }

    private func number(_ stack: NSStackView, _ title: String, _ key: String, _ fallback: Double,
                        _ range: ClosedRange<Double>, integer: Bool = false) {
        let field = NSTextField()
        field.identifier = .init(key)
        field.setAccessibilityLabel(title)
        field.widthAnchor.constraint(equalToConstant: 96).isActive = true
        numbers[key] = NumberField(field: field, label: title, section: tabs.numberOfTabViewItems - 1,
                                   range: range, fallback: fallback, integer: integer)
        row(stack, title, field)
    }

    private func entry(_ stack: NSStackView, _ title: String, _ key: String, _ fallback: String = "", file: Bool = false) {
        let field = NSTextField()
        field.identifier = .init(key)
        field.setAccessibilityLabel(title)
        field.lineBreakMode = file ? .byTruncatingMiddle : .byTruncatingTail
        strings[key] = (field, fallback)
        if file {
            let picker = button("Обзор…", #selector(pickPath))
            picker.identifier = .init(key)
            row(stack, title, field, picker)
        } else { row(stack, title, field) }
        field.superview?.trailingAnchor.constraint(equalTo: stack.trailingAnchor).isActive = true
    }

    private func buildPages() {
        var general = page()
        entry(general, "Файл модели", "model", file: true)
        general.addArrangedSubview(button("Модели в этой папке…", #selector(selectInstalledModel(_:))))
        language.identifier = .init("language")
        language.isEditable = true
        language.completes = true
        language.widthAnchor.constraint(equalToConstant: 160).isActive = true
        row(general, "Язык речи", language)
        strings["language"] = (language, "auto")
        number(general, "Ширина луча", "beamSize", 5, 1...32, integer: true)
        check(general, "Фильтровать тишину (VAD)", "vad_filter", true)
        general = group()
        check(general, "Проверять обновления на GitHub", "update_check_enabled", true)
        general.addArrangedSubview(button("Проверить обновления сейчас", #selector(checkRelease)))
        fullWidth(general, releaseStatus)
        login.setButtonType(.switch)
        login.title = "Запускать при входе в macOS"
        login.target = self
        login.action = #selector(toggleLogin)
        general.addArrangedSubview(login)
        note(general, "Автозапуск изменяется сразу в системных настройках входа.")

        supportFile(general, "Редактировать словарь", "dictionary.json")

        var audio = page()
        microphone.identifier = .init("microphoneUID")
        microphone.widthAnchor.constraint(lessThanOrEqualToConstant: 270).isActive = true
        row(audio, "Микрофон", microphone)
        row(audio, "Формат для Whisper", NSTextField(labelWithString: "16 000 Гц · моно"))
        audio = group()
        number(audio, "Нормализация пика", "input_normalize_peak", 0.35, 0...1)
        number(audio, "Предел усиления", "input_max_gain", 25, 1...100)
        note(audio, "Значение пика 0 отключает нормализацию.")

        var keys = page()
        for (mode, title) in [(ShortcutMode.dictation, "Диктовка"), (.cleanup, "Диктовка с очисткой"),
                              (.command, "Голосовая команда"), (.cancel, "Отмена записи")] {
            let label = NSTextField(labelWithString: "")
            label.widthAnchor.constraint(equalToConstant: 80).isActive = true
            label.lineBreakMode = .byTruncatingTail
            shortcutLabels[mode] = label
            let capture = ShortcutRecorder(title: "Записать…", target: nil, action: #selector(ShortcutRecorder.beginCapture))
            capture.target = capture
            capture.shortcutEvents = shortcutEvents
            capture.setAccessibilityLabel("Записать сочетание: " + title)
            capture.captured = { [weak self] binding in self?.setShortcut(binding, mode) }
            let clear = button("Сбросить", #selector(clearShortcut))
            clear.identifier = .init(mode.rawValue)
            clear.setAccessibilityLabel("Сбросить сочетание: " + title)
            row(keys, title, label, capture, clear)
        }
        keys.addArrangedSubview(NSStackView(views: [button("F5 для диктовки", #selector(useF5)),
                                                     button("Клавиатура macOS…", #selector(openKeyboardSettings))]))
        note(keys, "Для сочетания только из модификаторов нажмите и отпустите их вместе. F5 также может запускать Диктовку Apple. Её сочетание меняется в Системных настройках → Клавиатура.")
        keys = group()
        number(keys, "Порог удержания, с", "hotkey_tap_seconds", 0.45, 0.1...3)
        number(keys, "Ожидание сочетания, с", "hotkey_mode_grace_seconds", 0.2, 0...1)

        var delivery = page()
        menu(delivery, "Способ ввода", "deliveryMode", [("typewrite", "Посимвольный ввод"), ("paste", "Вставка через ⌘V"), ("ax", "Accessibility (AX)")])
        number(delivery, "Интервал печати, с", "typewrite_interval_seconds", 0.001, 0...1)
        note(delivery, "Меньший интервал ускоряет печать. При значении 0 текст вводится без искусственной паузы.")
        number(delivery, "Возврат буфера, с", "paste_restore_delay_seconds", 0.8, 0...10)
        delivery = group()
        check(delivery, "Оставлять результат в буфере обмена", "copyToClipboard", false)
        check(delivery, "Вводить текст во время диктовки", "live_dictation", false)

        var commands = page()
        check(commands, "Включить голосовые команды", "commandsEnabled", true)
        supportFile(commands, "Открыть commands.json", "commands.json")
        supportFile(commands, "Открыть журнал команд", "command-history.jsonl")
        commands = group()
        check(commands, "Останавливать запись при распознавании команды", "command_auto_stop", true)
        number(commands, "Интервал проверки, с", "command_poll_seconds", 0.9, 0.2...10)
        number(commands, "Предел записи, с", "command_listen_timeout_seconds", 15, 1...300)
        number(commands, "Ожидание тишины, с", "command_silence_timeout_seconds", 2.5, 0.2...60)
        number(commands, "Тишина после фразы, с", "command_capture_silence_seconds", 0.9, 0.1...10)
        number(commands, "Минимум аудио, с", "command_min_audio_seconds", 0.7, 0.1...10)
        number(commands, "Порог тишины (RMS)", "command_silence_rms", 0.008, 0.00001...1)

        var cleanup = page()
        entry(cleanup, "Модель Ollama", "ollamaModel")
        note(cleanup, "Оставьте поле пустым для автоматического выбора модели.")
        entry(cleanup, "Адрес Ollama", "ollamaBaseURL", "http://127.0.0.1:11434")
        number(cleanup, "Тайм-аут запроса, с", "ollamaTimeoutSeconds", 20, 1...600)
        cleanup.addArrangedSubview(NSStackView(views: [
            button("Установленные модели…", #selector(listModels(_:))),
            button("Скачать модель", #selector(downloadModel(_:)))
        ]))
        cleanup = group()
        supportFile(cleanup, "Открыть инструкции очистки", "cleanup-prompt.txt")

        let records = page()
        check(records, "Сохранять историю диктовок", "historyEnabled", false)
        records.addArrangedSubview(NSStackView(views: [button("Показать последние записи", #selector(showHistory)),
                                                       button("Очистить…", #selector(clearHistory))]))
        supportFile(records, "Открыть history.jsonl", "history.jsonl")
        history.identifier = .init("recentHistory")
        history.isSelectable = true
        fullWidth(records, history)

        let performance = page()
        check(performance, "Измерять производительность", "performanceTracking", true)
        fullWidth(performance, metrics)
        performance.addArrangedSubview(button("Обновить показатели", #selector(updateDiagnostics)))

        let api = page()
        entry(api, "Адрес сервера", "api_host", "127.0.0.1")
        number(api, "Порт", "api_port", 7777, 1...65535, integer: true)
        note(api, "Адрес и порт применяются после перезапуска приложения.")
        note(api, "POST /v1/audio/transcriptions\nGET /health\nGET /metrics")

        let health = page()
        fullWidth(health, status)
        health.addArrangedSubview(NSStackView(views: [micAccess, axAccess]))
        health.addArrangedSubview(button("Обновить диагностику", #selector(updateDiagnostics)))

        var advanced = page()
        row(advanced, "Движок", NSTextField(labelWithString: "whisper.cpp"))
        note(advanced, "CTranslate2 и выбор типа вычислений для него недоступны в macOS-сборке.")
        fullWidth(advanced, weights)
        advanced = group()
        entry(advanced, "Фильтр моделей Whisper", "allowed_models")
        note(advanced, "Пустой фильтр показывает все установленные веса. Для отбора укажите имена моделей через запятую.")
        entry(advanced, "Коды языков Whisper", "allowed_languages")
        entry(advanced, "Приоритет моделей Ollama", "preferred_ollama_cleanup_models")
        note(advanced, "Перечислите значения через запятую. Первой укажите предпочтительную модель очистки.")
        advanced = group()
        menu(advanced, "Устройство", "device", [("metal", "Metal"), ("cpu", "CPU")])
        number(advanced, "Потоки CPU", "threads", 4, 1...Double(max(64, ProcessInfo.processInfo.activeProcessorCount)), integer: true)
        entry(advanced, "whisper-cli", "cli", file: true)
        entry(advanced, "Модель VAD", "native_vad_path", file: true)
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
        message.stringValue = "Запрошена проверка обновлений."
        NotificationCenter.default.post(name: Notification.Name("LocalSTT.CheckRelease"), object: nil)
    }

    private func reloadDraft() {
        initialValues.removeAll()
        shortcuts = ModeShortcutSettings.saved(in: defaults)
        initialShortcuts = shortcuts
        for mode in ShortcutMode.allCases { shortcutLabels[mode]?.stringValue = shortcutTitle(shortcuts[mode]) }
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
        history.stringValue = ""
        message.stringValue = ""
    }

    @objc private func discard() {
        window?.makeFirstResponder(nil)
        reloadDraft()
        message.stringValue = "Изменения отменены."
    }

    @objc private func saveDraft() {
        window?.makeFirstResponder(nil)
        var values = [String: NSObject]()
        for (key, number) in numbers {
            let text = number.field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let value = Double(text.replacingOccurrences(of: ",", with: ".")), value.isFinite,
                  number.range.contains(value), !number.integer || value.rounded() == value else {
                sidebar.selectRowIndexes(IndexSet(integer: number.section), byExtendingSelection: false)
                number.field.selectText(nil)
                message.stringValue = "«\(number.label)»: введите \(number.integer ? "целое число" : "число") от \(number.range.lowerBound) до \(number.range.upperBound)."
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
        reloadDraft()
        refreshDiagnostics()
        message.stringValue = "Настройки сохранены."
    }

    private func setShortcut(_ shortcut: ModeShortcut?, _ mode: ShortcutMode) {
        shortcuts[mode] = shortcut
        shortcutLabels[mode]?.stringValue = shortcutTitle(shortcut)
        if shortcut?.keyCode == 96 && shortcut?.modifiers == 0 { openKeyboardSettings() }
    }

    @objc private func openKeyboardSettings() {
        let opened = openKeyboardPane()
        message.stringValue = opened ? "После настройки Диктовки Apple вернитесь и нажмите «Сохранить»." :
            "Откройте Системные настройки → Клавиатура → Диктовка."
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
            login.title = state == .requiresApproval ? "Автозапуск ожидает разрешения в macOS" : "Запускать при входе в macOS"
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
            message.stringValue = "Выберите файл модели, чтобы открыть его папку."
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
                let title = file.lastPathComponent + (name.contains(".en") ? " (только английский)" : "")
                let item = menu.addItem(withTitle: title, action: #selector(chooseWeight(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = file.path
                item.state = path == file.path ? .on : .off
            }
            guard !menu.items.isEmpty else { message.stringValue = "В этой папке нет подходящих файлов весов."; return }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY), in: sender)
        } catch { message.stringValue = error.localizedDescription }
    }

    @objc private func chooseWeight(_ item: NSMenuItem) {
        if let path = item.representedObject as? String { strings["model"]?.0.stringValue = path }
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
            message.stringValue = "Введите название модели для загрузки."
            modelField.selectText(nil)
            return
        }
        // pullModel also saves its selection. Keep the operation isolated from the user's draft.
        let suite = "LocalSTT.Ollama." + UUID().uuidString
        guard let operation = UserDefaults(suiteName: suite) else { return }
        operation.set(address, forKey: "ollamaBaseURL")
        let modes = DictationModes(defaults: operation, directory: historyURL.deletingLastPathComponent())
        sender.isEnabled = false
        message.stringValue = download ? "Загрузка модели…" : "Получение списка моделей…"
        Task { @MainActor in
            defer { sender.isEnabled = true; operation.removePersistentDomain(forName: suite) }
            do {
                if download {
                    try await modes.pullModel(name)
                    message.stringValue = "Модель загружена: " + name
                } else {
                    let models = try await modes.installedModels()
                    message.stringValue = models.isEmpty ? "Установленных моделей нет." : ""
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

    @objc private func chooseModel(_ item: NSMenuItem) { strings["ollamaModel"]?.0.stringValue = item.title }

    private func supportFile(_ stack: NSStackView, _ title: String, _ filename: String) {
        let control = button(title, #selector(openSupportFile))
        control.identifier = .init(filename)
        stack.addArrangedSubview(control)
    }

    @objc private func openSupportFile(_ sender: NSButton) {
        guard let filename = sender.identifier?.rawValue else { return }
        let url = historyURL.deletingLastPathComponent().appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: url.path),
              let editor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") else {
            message.stringValue = "Файл недоступен: \(filename)"
            return
        }
        NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: .init()) { _, error in
            if let error { DispatchQueue.main.async { self.message.stringValue = error.localizedDescription } }
        }
    }

    @objc private func showHistory() {
        do {
            let text = try String(contentsOf: historyURL, encoding: .utf8)
            let entries = text.split(separator: "\n").reversed().lazy.compactMap { line -> String? in
                guard let entry = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let transcript = entry["text"] as? String else { return nil }
                return [entry["ts"] as? String, transcript].compactMap { $0 }.joined(separator: "\n")
            }.prefix(100)
            history.stringValue = entries.isEmpty ? "Сохранённых записей нет." : entries.joined(separator: "\n\n")
        } catch let error as NSError {
            history.stringValue = error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError
                ? "Сохранённых записей нет." : error.localizedDescription
        }
    }

    @objc private func clearHistory() {
        guard let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Удалить все сохранённые диктовки?"
        alert.informativeText = "Восстановить историю после удаления нельзя."
        alert.addButton(withTitle: "Отмена")
        alert.addButton(withTitle: "Удалить").hasDestructiveAction = true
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
        add("Системный по умолчанию", "")
        let types: [AVCaptureDevice.DeviceType]
        if #available(macOS 14, *) { types = [.microphone, .external] }
        else { types = [.builtInMicrophone, .externalUnknown] }
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .audio, position: .unspecified)
        for device in discovery.devices { add(device.localizedName, device.uniqueID) }
        if microphone.indexOfItem(withRepresentedObject: uid) < 0 { add("Недоступен: \(uid)", uid) }
        microphone.selectItem(at: microphone.indexOfItem(withRepresentedObject: uid))
        microphone.toolTip = uid.isEmpty ? nil : uid
    }

    @objc private func updateDiagnostics() { DispatchQueue.main.async { self.refreshDiagnostics() } }

    @objc private func requestAccessibility() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        refreshDiagnostics()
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
        if let latest = defaults.string(forKey: "newRelease") { release += " · Доступна версия " + latest }
        if let last = defaults.object(forKey: "lastReleaseCheck") as? Double {
            release += " · Проверено " + DateFormatter.localizedString(from: Date(timeIntervalSince1970: last),
                                                                       dateStyle: .short, timeStyle: .short)
        }
        releaseStatus.stringValue = release
        let mic: String
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: mic = "разрешён"
        case .denied: mic = "доступ запрещён"
        case .restricted: mic = "доступ ограничен"
        case .notDetermined: mic = "доступ ещё не запрошен"
        @unknown default: mic = "неизвестно"
        }
        let authorization = AVCaptureDevice.authorizationStatus(for: .audio)
        micAccess.isEnabled = authorization == .notDetermined || authorization == .denied
        micAccess.title = authorization == .denied ? "Настроить микрофон…" : "Разрешить микрофон…"
        axAccess.isEnabled = !AXIsProcessTrusted()
        let hid: String
        switch IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) {
        case kIOHIDAccessTypeGranted: hid = "разрешён"
        case kIOHIDAccessTypeDenied: hid = "доступ запрещён"
        default: hid = "доступ не определён"
        }
        status.stringValue = [
            "Микрофон: \(mic)",
            "Универсальный доступ: \(AXIsProcessTrusted() ? "разрешён" : "нет доступа")",
            "Мониторинг ввода: \(hid)",
            "whisper-cli: \(validFile(RuntimePaths().path(.cli, in: defaults), key: "cli") ? "исполняемый файл доступен" : "проверьте путь и права")",
            "Модель: \(validFile(RuntimePaths().path(.model, in: defaults), key: "model") ? "файл доступен для чтения" : "выберите доступный файл")"
        ].joined(separator: "\n")
        func duration(_ key: String) -> String {
            guard let seconds = (defaults.object(forKey: key) as? NSNumber)?.doubleValue,
                  seconds.isFinite, seconds >= 0 else { return "нет данных" }
            return String(format: "%.2f с", seconds)
        }
        metrics.stringValue = "Последняя запись: \(duration("lastAudioSeconds"))\nРаспознавание: \(duration("lastRecognitionSeconds"))\nОчистка: \(duration("lastCleanupSeconds"))"
        if let error = defaults.string(forKey: "lastCleanupError") { metrics.stringValue += "\nОшибка очистки: " + error }

    }
}
