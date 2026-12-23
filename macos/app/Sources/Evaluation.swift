import AppKit
import AVFoundation

struct EvaluationRecording {
    let id: String
    let wav: URL
    let info: [String: Any]
    let reference: String?
}

struct EvaluationStore {
    static let defaultKeep = 50
    private static let lock = NSLock()
    private let folder: URL
    private let fm = FileManager.default

    init(directory: URL) {
        folder = directory.appendingPathComponent("eval", isDirectory: true)
    }

    private func locked<T>(_ work: () throws -> T) rethrows -> T {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return try work()
    }

    private func valid(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count < 64 && id.utf8.allSatisfy { (48...57).contains($0) || $0 == 45 }
    }

    private func file(_ id: String, _ suffix: String) -> URL {
        folder.appendingPathComponent(id + suffix)
    }

    private func ids() throws -> [String] {
        do {
            return try fm.contentsOfDirectory(atPath: folder.path)
                .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.filter(valid).sorted()
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    // AudioCapture finalizes a canonical 44-byte PCM header before publishing its WAV.
    private func duration(of url: URL) throws -> Double {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        let h = try handle.read(upToCount: 44) ?? Data()
        guard h.count == 44, length >= 44 else { throw CocoaError(.fileReadCorruptFile) }
        func uint32(_ i: Int) -> UInt64 {
            (0..<4).reduce(0) { $0 | UInt64(h[i + $1]) << (8 * $1) }
        }
        guard h[0..<4] == Data("RIFF".utf8), h[8..<16] == Data("WAVEfmt ".utf8),
              uint32(4) == length - 8, uint32(16) == 16, uint32(20) == 65537,
              uint32(24) == 16000, uint32(28) == 32000, uint32(32) == 0x00100002,
              h[36..<40] == Data("data".utf8), uint32(40) == length - 44,
              length % 2 == 0 else { throw CocoaError(.fileReadCorruptFile) }
        return Double(length - 44) / 32000
    }

    @discardableResult
    func save(wav: URL, info: [String: Any], keep: Int = defaultKeep) throws -> String {
        try locked {
            let seconds = try duration(of: wav)
            let date = Date()
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
            let stamp = formatter.string(from: date)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            var id = stamp
            var counter = 0
            while [".json", ".wav", ".ref.txt"].contains(where: { fm.fileExists(atPath: file(id, $0).path) }) {
                counter += 1
                id = stamp + String(format: "-%06d", counter)
            }
            var metadata = info
            metadata["id"] = id
            metadata["ts"] = ISO8601DateFormatter().string(from: date)
            metadata["duration"] = seconds
            metadata["audio_seconds"] = seconds
            guard JSONSerialization.isValidJSONObject(metadata) else { throw CocoaError(.propertyListWriteInvalid) }
            let json = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
            let audio = file(id, ".wav")
            let staging = folder.appendingPathComponent("." + UUID().uuidString)
            defer { try? fm.removeItem(at: staging) }
            try fm.copyItem(at: wav, to: staging)
            try fm.moveItem(at: staging, to: audio)
            do { try json.write(to: file(id, ".json"), options: .atomic) }
            catch { try? fm.removeItem(at: audio); throw error }
            let unchecked = try ids().filter { !fm.fileExists(atPath: file($0, ".ref.txt").path) }
            for old in unchecked.dropLast(min(unchecked.count, max(0, keep))) { try remove(old) }
            return id
        }
    }

    func list() throws -> [EvaluationRecording] {
        try locked {
            try ids().reversed().map { id in
                let json = try Data(contentsOf: file(id, ".json"))
                let info = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
                let ref = file(id, ".ref.txt")
                let reference = fm.fileExists(atPath: ref.path) ? try String(contentsOf: ref, encoding: .utf8) : nil
                return EvaluationRecording(id: id, wav: file(id, ".wav"), info: info, reference: reference)
            }
        }
    }

    func confirm(id: String, text: String) throws {
        try locked {
            guard valid(id), fm.fileExists(atPath: file(id, ".json").path) else { throw CocoaError(.fileNoSuchFile) }
            try text.trimmingCharacters(in: .whitespacesAndNewlines)
                .write(to: file(id, ".ref.txt"), atomically: true, encoding: .utf8)
        }
    }

    private func remove(_ id: String) throws {
        guard valid(id) else { throw CocoaError(.fileReadInvalidFileName) }
        for suffix in [".ref.txt", ".wav", ".json"] {
            let url = file(id, suffix)
            if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        }
    }

    func delete(id: String) throws { try locked { try remove(id) } }
}

final class EvaluationPane: NSView {
    private let store: EvaluationStore
    private let russian: Bool
    private var recordings: [EvaluationRecording] = []
    private var player: AVAudioPlayer?
    private let picker = NSPopUpButton()
    private let editor = NSTextView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private var actions: [NSButton] = []

    init(store: EvaluationStore, russian: Bool) {
        self.store = store
        self.russian = russian
        super.init(frame: .zero)
        picker.target = self
        picker.action = #selector(selectRecording)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        editor.isRichText = false
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        scroll.documentView = editor
        let reload = button("Refresh", "Обновить", #selector(refresh))
        let top = NSStackView(views: [picker, reload])
        actions = [button("Play", "Прослушать", #selector(play)),
                   button("Confirm text", "Подтвердить текст", #selector(confirm)),
                   button("Delete", "Удалить", #selector(deleteRecording))]
        let buttons = NSStackView(views: actions)
        let label = NSTextField(labelWithString: tr("Correct transcript", "Правильный текст"))
        let stack = NSStackView(views: [top, label, scroll, buttons, status])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor), scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 70),
            top.widthAnchor.constraint(equalTo: stack.widthAnchor), status.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        refresh()
    }

    required init?(coder: NSCoder) { nil }

    private func tr(_ en: String, _ ru: String) -> String { russian ? ru : en }
    private func button(_ en: String, _ ru: String, _ action: Selector) -> NSButton {
        NSButton(title: tr(en, ru), target: self, action: action)
    }

    private var selected: EvaluationRecording? {
        let index = picker.indexOfSelectedItem
        return recordings.indices.contains(index) ? recordings[index] : nil
    }

    @objc func refresh() {
        let id = selected?.id
        do {
            recordings = try store.list()
            picker.removeAllItems()
            for item in recordings { picker.addItem(withTitle: (item.reference == nil ? "" : "✓ ") + item.id) }
            if let index = recordings.firstIndex(where: { $0.id == id }) { picker.selectItem(at: index) }
            selectRecording()
        } catch { status.stringValue = error.localizedDescription }
    }

    @objc private func selectRecording() {
        player?.stop()
        player = nil
        let item = selected
        editor.string = item?.reference ?? (item?.info["text"] as? String ?? "")
        editor.isEditable = item != nil
        actions.forEach { $0.isEnabled = item != nil }
        status.stringValue = item == nil ? tr("No recordings", "Нет записей") : ""
    }

    @objc private func play() {
        guard let item = selected else { return }
        do {
            player = try AVAudioPlayer(contentsOf: item.wav)
            if player?.play() != true { status.stringValue = tr("Playback failed", "Ошибка воспроизведения") }
        } catch { status.stringValue = error.localizedDescription }
    }

    @objc private func confirm() {
        guard let item = selected else { return }
        do { try store.confirm(id: item.id, text: editor.string); refresh() }
        catch { status.stringValue = error.localizedDescription }
    }

    @objc private func deleteRecording() {
        guard let item = selected else { return }
        let alert = NSAlert()
        alert.messageText = tr("Delete this recording?", "Удалить эту запись?")
        alert.informativeText = item.id
        alert.addButton(withTitle: tr("Cancel", "Отмена"))
        alert.addButton(withTitle: tr("Delete", "Удалить"))
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        do { try store.delete(id: item.id); refresh() }
        catch { status.stringValue = error.localizedDescription }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { player?.stop() }
        super.viewWillMove(toWindow: newWindow)
    }
}
