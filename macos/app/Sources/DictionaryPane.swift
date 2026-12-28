import AppKit

@MainActor
final class DictionaryPane: NSStackView {
    private let store: DictionaryStore
    private let rows = NSStackView()
    private var russian = false
    private var removing = false

    init(directory: URL) {
        store = DictionaryStore(directory: directory)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        let document = FlippedDocument()
        scroll.documentView = document
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 8
        rows.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(rows)
        addArrangedSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.widthAnchor.constraint(equalTo: widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 180),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            rows.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 8),
            rows.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -8),
            rows.topAnchor.constraint(equalTo: document.topAnchor, constant: 8),
            rows.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -8)
        ])
        document.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor)
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(dictionaryChanged(_:)),
                                               name: DictionaryStore.changed, object: nil)
        refresh(russian: false)
    }

    required init?(coder: NSCoder) { nil }

    func refresh(russian: Bool) {
        self.russian = russian
        for row in rows.arrangedSubviews {
            rows.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        do {
            let data = try store.read().data
            let automatic = Set(data["auto_terms"] as? [String] ?? [])
            let terms = data["terms"] as? [String] ?? []
            let replacements = data["replacements"] as? [String: String] ?? [:]
            heading(local("Terms", "Термины"))
            if terms.isEmpty { rows.addArrangedSubview(label(local("No terms", "Нет терминов"))) }
            for term in terms {
                let title = automatic.contains(term) ? term + local(" (automatic)", " (автоматически)") : term
                addRow(title, entry: .term(term))
            }
            heading(local("Replacements", "Замены"))
            if replacements.isEmpty { rows.addArrangedSubview(label(local("No replacements", "Нет замен"))) }
            for (key, value) in replacements.sorted(by: { $0.key.localizedStandardCompare($1.key) == .orderedAscending }) {
                addRow("\(key) → \(value)", entry: .replacement(key))
            }
        } catch {
            rows.addArrangedSubview(label(local("Could not read the dictionary.", "Не удалось прочитать словарь.")))
        }
    }

    nonisolated static func updateIfNeeded(directory: URL, defaults: UserDefaults) {
        DictionaryStore.enqueueUpdate(directory: directory, defaults: defaults)
    }

    @objc private func dictionaryChanged(_ notification: Notification) {
        guard (notification.object as? URL)?.path == store.directory.path else { return }
        refresh(russian: russian)
    }

    private func local(_ english: String, _ russian: String) -> String { self.russian ? russian : english }

    private func label(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.lineBreakMode = .byTruncatingTail
        field.toolTip = text
        return field
    }

    private func heading(_ title: String) {
        let field = label(title)
        field.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        rows.addArrangedSubview(field)
    }

    private func addRow(_ title: String, entry: DictionaryStore.Entry) {
        let field = label(title)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let button = RemoveButton(title: local("Remove", "Удалить"), target: self, action: #selector(confirmRemoval(_:)))
        button.entry = entry
        button.isEnabled = !removing
        button.setAccessibilityLabel(local("Remove ", "Удалить ") + title)
        let row = NSStackView(views: [field, button])
        row.alignment = .centerY
        row.distribution = .fill
        rows.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
    }

    @objc private func confirmRemoval(_ sender: RemoveButton) {
        guard !removing, let entry = sender.entry else { return }
        let alert = NSAlert()
        switch entry {
        case .term(let term):
            alert.messageText = local("Remove term?", "Удалить термин?")
            alert.informativeText = local("“\(term)” will be blocked from automatic updates.",
                                          "«\(term)» будет исключён из автоматических обновлений.")
        case .replacement(let key):
            alert.messageText = local("Remove replacement?", "Удалить замену?")
            alert.informativeText = key
        }
        alert.addButton(withTitle: local("Cancel", "Отмена"))
        let removeButton = alert.addButton(withTitle: local("Remove", "Удалить"))
        removeButton.hasDestructiveAction = true
        removeButton.keyEquivalent = ""
        if let window {
            alert.beginSheetModal(for: window) { [weak self] response in
                if response == .alertSecondButtonReturn { self?.remove(entry) }
            }
        } else if alert.runModal() == .alertSecondButtonReturn {
            remove(entry)
        }
    }

    private func remove(_ entry: DictionaryStore.Entry) {
        guard !removing else { return }
        removing = true
        for row in rows.arrangedSubviews {
            (row as? NSStackView)?.arrangedSubviews.compactMap { $0 as? RemoveButton }.forEach { $0.isEnabled = false }
        }
        let store = self.store
        DictionaryStore.queue.async { [weak self] in
            let result = Result { try store.remove(entry) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.removing = false
                self.refresh(russian: self.russian)
                if case .failure(let error) = result {
                    let alert = NSAlert()
                    alert.messageText = self.local("Could not update the dictionary.", "Не удалось обновить словарь.")
                    alert.informativeText = error.localizedDescription
                    alert.addButton(withTitle: self.local("OK", "ОК"))
                    if let window = self.window { alert.beginSheetModal(for: window) }
                    else { alert.runModal() }
                }
            }
        }
    }

    private final class FlippedDocument: NSView {
        override var isFlipped: Bool { true }
    }

    private final class RemoveButton: NSButton {
        var entry: DictionaryStore.Entry?
    }
}

struct DictionaryStore: Sendable {
    enum Entry: Sendable {
        case term(String)
        case replacement(String)
    }

    static let queue = DispatchQueue(label: "LocalSTT.dictionary", qos: .utility)
    static let changed = Notification.Name("LocalSTT.dictionaryChanged")
    private static let blocklistName = "dictionary-blocklist.txt"
    let directory: URL
    private let bundledBlocklist: URL?
    private let bundledDictionary: URL?
    private var dictionary: URL { directory.appendingPathComponent("dictionary.json") }
    private var blocklist: URL { directory.appendingPathComponent(Self.blocklistName) }

    init(directory: URL, bundledBlocklist: URL? = Bundle.main.url(forResource: "dictionary-blocklist", withExtension: "txt"),
         bundledDictionary: URL? = Bundle.main.url(forResource: "dictionary", withExtension: "json")) {
        self.directory = directory.standardizedFileURL.resolvingSymlinksInPath()
        self.bundledBlocklist = bundledBlocklist
        self.bundledDictionary = bundledDictionary
    }

    // UserDefaults supports concurrent reads and writes across the caller and the worker.
    private struct UpdatePreferences: @unchecked Sendable {
        let defaults: UserDefaults

        var enabled: Bool {
            defaults.bool(forKey: "dictionary_auto_update") && defaults.bool(forKey: "historyEnabled")
        }
    }

    static func enqueueUpdate(directory: URL, defaults: UserDefaults) {
        let preferences = UpdatePreferences(defaults: defaults)
        guard preferences.enabled else { return }
        queue.async {
            guard preferences.enabled else { return }
            let defaults = preferences.defaults
            let store = DictionaryStore(directory: directory)
            let key = "dictionary_last_auto_update:" + store.directory.path
            let now = Date()
            if let last = defaults.object(forKey: key) as? Date, (0..<86_400).contains(now.timeIntervalSince(last)) { return }
            do {
                guard let changed = try store.update(now: now, shouldApply: { preferences.enabled }) else { return }
                defaults.set(now, forKey: key)
                if changed {
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(name: Self.changed, object: store.directory)
                    }
                }
            } catch {
                store.log(["daily update failed: \(error.localizedDescription)"])
            }
        }
    }

    func read() throws -> (data: [String: Any], original: Data) {
        let original: Data
        if let local = try Self.readIfPresent(dictionary) {
            original = local
        } else if let bundledDictionary {
            original = try Data(contentsOf: bundledDictionary)
        } else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSURLErrorKey: dictionary])
        }
        guard let data = try JSONSerialization.jsonObject(with: original) as? [String: Any],
              data["terms"] == nil || data["terms"] is [String],
              data["auto_terms"] == nil || data["auto_terms"] is [String],
              data["replacements"] == nil || data["replacements"] is [String: String] else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: dictionary])
        }
        return (data, original)
    }

    private static func readIfPresent(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private func blocklistContents() throws -> (local: Data?, text: String) {
        let local = try Self.readIfPresent(blocklist)
        let bytes = try local ?? bundledBlocklist.map { try Data(contentsOf: $0) }
        guard let bytes else { return (nil, "# Words the daily dictionary update must never add.\n") }
        let hasBOM = bytes.starts(with: [0xef, 0xbb, 0xbf])
        guard let text = String(data: hasBOM ? bytes.dropFirst(3) : bytes, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return (local, hasBOM ? "\u{feff}" + text : text)
    }

    private func patterns(_ text: String) -> [String] {
        let body = text.hasPrefix("\u{feff}") ? String(text.dropFirst()) : text
        return body.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    private func blocked(_ term: String, by patterns: [String]) -> Bool {
        patterns.contains { fnmatch($0, term.lowercased(), FNM_NOESCAPE) == 0 }
    }

    func remove(_ entry: Entry) throws {
        var (data, original) = try read()
        switch entry {
        case .term(let term):
            let lower = term.lowercased()
            let terms = data["terms"] as? [String] ?? []
            let remaining = terms.filter { $0.lowercased() != lower }
            guard remaining.count != terms.count else { return }
            data["terms"] = remaining
            let auto = (data["auto_terms"] as? [String] ?? []).filter { $0.lowercased() != lower }
            data["auto_terms"] = auto.isEmpty ? nil : auto

            let (local, text) = try blocklistContents()
            var updated = text
            if !blocked(term, by: patterns(text)), !lower.contains(where: \.isNewline), !lower.contains("\0") {
                // Bracket expressions quote literal glob metacharacters, including a leading comment marker.
                let pattern = lower.map { "*?[#".contains($0) ? "[\($0)]" : String($0) }.joined()
                if !updated.isEmpty, updated.last?.isNewline != true { updated += "\n" }
                updated += pattern + "\n"
            }
            try save(data, original: original, blocklistChange: local == nil || updated != text ? (local, updated) : nil)
            log(["removed by you: \(term) (blocked)"])
        case .replacement(let key):
            var replacements = data["replacements"] as? [String: String] ?? [:]
            guard let value = replacements.removeValue(forKey: key) else { return }
            data["replacements"] = replacements
            try save(data, original: original)
            log(["removed replacement by you: \(key) → \(value)"])
        }
    }

    private func save(_ data: [String: Any], original: Data, blocklistChange: (Data?, String)? = nil) throws {
        var encoded = try JSONSerialization.data(withJSONObject: data, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        encoded.append(10)
        let folder = directory.appendingPathComponent("dictionary-backups", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let clock = ISO8601DateFormatter()
        clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stamp = clock.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let backup = folder.appendingPathComponent("dictionary-\(stamp)-\(UUID().uuidString).json")
        try original.write(to: backup, options: .atomic)
        if let (_, updated) = blocklistChange {
            try Data(updated.utf8).write(to: blocklist, options: .atomic)
        }
        do {
            // An editor can change the file while the updater is deciding what to add.
            guard try read().original == original else {
                throw CocoaError(.fileWriteUnknown, userInfo: [
                    NSLocalizedDescriptionKey: "The dictionary changed on disk. Try again."
                ])
            }
            try encoded.write(to: dictionary, options: .atomic)
        } catch {
            if let (prior, _) = blocklistChange {
                if let prior { try? prior.write(to: blocklist, options: .atomic) }
                else { try? fm.removeItem(at: blocklist) }
            }
            throw error
        }

        let old = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
        let backups = old.filter {
            $0.lastPathComponent != backup.lastPathComponent && $0.lastPathComponent.hasPrefix("dictionary-")
                && $0.pathExtension == "json"
                && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.sorted { $0.lastPathComponent > $1.lastPathComponent }
        for item in backups.dropFirst(29) { try? fm.removeItem(at: item) }
    }

    private func log(_ messages: [String]) {
        let url = directory.appendingPathComponent("dictionary-changes.log")
        let stamp = ISO8601DateFormatter().string(from: Date())
        let lines = messages.map { message in
            stamp + " " + message.components(separatedBy: .newlines).joined(separator: " ") + "\n"
        }.joined()
        do {
            if !FileManager.default.fileExists(atPath: url.path) {
                try Data().write(to: url, options: .withoutOverwriting)
            }
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: Data(lines.utf8))
        } catch {
            NSLog("LocalSTT dictionary log: %@", error.localizedDescription)
        }
    }

    /// nil means no history was available or the update was cancelled before applying.
    func update(now: Date, shouldApply: () -> Bool = { true }) throws -> Bool? {
        let history = directory.appendingPathComponent("history.jsonl")
        let scan: HistoryScan
        do {
            scan = try HistoryScan(history: history, now: now)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        guard scan.isUsable, shouldApply() else { return nil }

        var (data, original) = try read()
        let patterns = try patterns(blocklistContents().text)
        let oldTerms = data["terms"] as? [String] ?? []
        let oldAuto = data["auto_terms"] as? [String] ?? []
        let oldTermSet = Set(oldTerms)
        let auto = oldAuto.filter { oldTermSet.contains($0) }
        let autoSet = Set(auto)
        let manual = oldTerms.filter { !autoSet.contains($0) }
        var messages: [String] = []
        var kept: [String] = []
        for term in auto {
            let count = scan.words[term.lowercased()]?.all.total ?? 0
            if count < 2 {
                messages.append("dropped \(term) (\(count) times in 7 days)")
            } else if blocked(term, by: patterns) {
                messages.append("dropped \(term) (blocked)")
            } else {
                kept.append(term)
            }
        }

        let existing = Set((manual + kept).map { $0.lowercased() })
        let ranked = scan.words.sorted {
            if $0.value.all.total == $1.value.all.total { return $0.key < $1.key }
            return $0.value.all.total > $1.value.all.total
        }
        var prompt: Prompt? = Prompt()
        for term in manual + kept {
            prompt = prompt?.appending(term)
            if prompt == nil { break }
        }
        var added: [String] = []
        for (lower, word) in ranked {
            guard word.all.total >= 5, word.dictations >= 3, !existing.contains(lower),
                  !blocked(lower, by: patterns),
                  let shape = (word.inner.total == 0 ? word.all : word.inner).shape else { continue }
            if shape.isName && (HistoryScan.stopwords.contains(lower) ||
                                scan.cyrillicCount(soundingLike: shape.term, threshold: 3 * word.all.total) >= 3 * word.all.total) {
                continue
            }
            if let trial = prompt?.appending(shape.term) {
                prompt = trial
                added.append(shape.term)
                messages.append("added \(shape.term) (\(word.all.total) times in 7 days)")
            } else {
                messages.append("not added \(shape.term) (\(word.all.total) times): does not fit the prompt")
            }
        }

        guard shouldApply() else { return nil }
        let newAuto = kept + added
        let terms = manual + newAuto
        let changed = terms != oldTerms || newAuto != oldAuto
        if changed {
            data["terms"] = terms
            data["auto_terms"] = newAuto.isEmpty ? nil : newAuto
            try save(data, original: original)
        } else {
            messages.append("daily update: no change (\(terms.count) terms, \(newAuto.count) automatic)")
        }
        log(messages)
        return changed
    }
}

// Match the macOS prompt's deduplication and 600-scalar limit without loading a model.
private struct Prompt {
    private var selected: [(String, NSRegularExpression)] = []

    func appending(_ raw: String) -> Self? {
        let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return self }
        let boundary = #"[\p{L}\p{M}\p{N}_-]"#
        let escaped = NSRegularExpression.escapedPattern(for: term)
        guard let pattern = try? NSRegularExpression(pattern: "(?<!" + boundary + ")" + escaped + "(?!" + boundary + ")",
                                                      options: .caseInsensitive) else { return self }
        func contains(_ pattern: NSRegularExpression, in text: String) -> Bool {
            pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        }
        if selected.contains(where: { contains(pattern, in: $0.0) }) { return self }
        var trial = self
        trial.selected = selected.filter { !contains($0.1, in: term) }
        trial.selected.append((term, pattern))
        let body = trial.selected.map(\.0).joined(separator: ", ")
        return "We talk about ".unicodeScalars.count + body.unicodeScalars.count + 1 <= 600 ? trial : nil
    }
}

private struct HistoryScan {
    struct Spellings {
        var total = 0
        private var counts: [String: Int] = [:]
        private var order: [String] = []

        mutating func record(_ spelling: String) {
            if counts[spelling] == nil { order.append(spelling) }
            counts[spelling, default: 0] += 1
            total += 1
        }

        var shape: (term: String, isName: Bool)? {
            guard let term = order.max(by: { counts[$0, default: 0] < counts[$1, default: 0] }) else { return nil }
            let letters = term.filter(\.isLetter)
            if term.contains(where: \.isNumber) { return (term, false) }
            if letters.allSatisfy(\.isUppercase) {
                return (2...5).contains(letters.count) ? (term, false) : nil
            }
            if term.dropFirst().contains(where: \.isUppercase), term.contains(where: \.isLowercase) {
                return (term, false)
            }
            let capitalized = order.reduce(0) { count, spelling in
                count + (spelling.first?.isUppercase == true ? counts[spelling, default: 0] : 0)
            }
            if term.first?.isUppercase == true, total >= 2, capitalized * 5 >= total * 4 { return (term, true) }
            return nil
        }
    }

    struct Word {
        var all = Spellings()
        var inner = Spellings()
        var dictations = 0
    }

    private struct Row: Decodable {
        let ts: String
        let text: String
    }

    static let stopwords = Set("a an and are as at be but by do for from has have i if in is it its me my no not of on or our so that the this to up us was we what when will with you your yes ok".split(separator: " ").map(String.init))
    private static let latin = try! NSRegularExpression(pattern: #"[A-Za-z][A-Za-z0-9]*(?:[-._'][A-Za-z0-9]+)*"#)
    private static let cyrillic = try! NSRegularExpression(pattern: "[А-Яа-яЁё]+")
    private static let sentenceEnd = try! NSRegularExpression(pattern: #"[.!?…:;\n]\s*$"#)
    private(set) var words: [String: Word] = [:]
    private var cyrillic: [String: Int] = [:]
    private var hadBytes = false
    private var hadDatedRow = false
    var isUsable: Bool { !hadBytes || hadDatedRow }

    init(history: URL, now: Date) throws {
        let file = try FileHandle(forReadingFrom: history)
        defer { try? file.close() }
        let since = now.addingTimeInterval(-7 * 86_400)
        let standard = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let decoder = JSONDecoder()

        func consume(_ bytes: Data) {
            guard let row = try? decoder.decode(Row.self, from: bytes),
                  let date = standard.date(from: row.ts) ?? fractional.date(from: row.ts) else { return }
            hadDatedRow = true
            if date >= since, date <= now { record(row.text) }
        }

        var pending = Data()
        while let chunk = try file.read(upToCount: 64 * 1024), !chunk.isEmpty {
            hadBytes = true
            pending.append(chunk)
            var start = pending.startIndex
            while let end = pending[start...].firstIndex(of: 10) {
                consume(pending[start..<end])
                start = end + 1
            }
            pending.removeSubrange(..<start)
        }
        if !pending.isEmpty { consume(pending) }
    }

    private mutating func record(_ text: String) {
        let string = text as NSString
        let range = NSRange(location: 0, length: string.length)
        var seen = Set<String>()
        var previousEnd = 0
        for match in Self.latin.matches(in: text, range: range) {
            let gap = NSRange(location: previousEnd, length: match.range.location - previousEnd)
            let atStart = (previousEnd == 0 && string.substring(with: gap).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                || Self.sentenceEnd.firstMatch(in: text, range: gap) != nil
            previousEnd = NSMaxRange(match.range)
            let spelling = string.substring(with: match.range)
            guard spelling.utf8.count >= 2 else { continue }
            let lower = spelling.lowercased()
            words[lower, default: Word()].all.record(spelling)
            if !atStart { words[lower, default: Word()].inner.record(spelling) }
            if seen.insert(lower).inserted { words[lower, default: Word()].dictations += 1 }
        }
        for match in Self.cyrillic.matches(in: text, range: range) {
            cyrillic[string.substring(with: match.range).lowercased(), default: 0] += 1
        }
    }

    // Only ordinary title-case names use the upstream phonetic false-positive filter.
    private static let transliteration = Dictionary(uniqueKeysWithValues:
        zip("абвгдеёзийклмнопрстуфхыэ", "abvgdeeziiklmnoprstufhie".map(String.init)))
        .merging(["ж": "zh", "ц": "ts", "ч": "ch", "ш": "sh", "щ": "sch", "ю": "iu", "я": "ia", "ъ": "", "ь": ""]) { _, new in new }
    private static let endings = ["ами", "ями", "ого", "ему", "ом", "ем", "ой", "ей", "ах", "ях", "ам", "ям", "ов", "ев",
                                  "ы", "и", "а", "я", "у", "ю", "е"]
    private static let substitutions = [("dzh", "j"), ("zh", "j"), ("dge", "j"), ("ph", "f"), ("ck", "k"),
                                        ("qu", "kv"), ("q", "k"), ("x", "ks"), ("w", "v"), ("ee", "i"),
                                        ("ea", "e"), ("oo", "u"), ("au", "o"), ("y", "i")]

    private static func phonetic(_ term: String) -> [Character] {
        var sound = term.lowercased().filter { $0.isLetter || $0.isNumber }
        for (old, new) in substitutions { sound = sound.replacingOccurrences(of: old, with: new) }
        if sound.hasSuffix("ge") { sound = String(sound.dropLast(2)) + "j" }
        sound = sound.replacingOccurrences(of: "c(?=[ei])", with: "s", options: .regularExpression)
            .replacingOccurrences(of: "c", with: "k")
        if sound.count > 3, sound.hasSuffix("e"), let prior = sound.dropLast().last, !"aeiou".contains(prior) {
            sound.removeLast()
        }
        var result: [Character] = []
        for letter in sound where result.last != letter { result.append(letter) }
        return result
    }

    func cyrillicCount(soundingLike term: String, threshold: Int) -> Int {
        let key = Self.phonetic(term)
        guard key.count >= 4 else { return 0 }
        let limit = key.count < 6 ? 0 : (key.count < 10 ? 1 : 2)
        var total = 0
        for (word, count) in cyrillic where word.count >= 3 {
            let normalized = word.replacingOccurrences(of: "ё", with: "е")
            let stems = [normalized] + Self.endings.compactMap { ending -> String? in
                guard normalized.hasSuffix(ending), normalized.count - ending.count >= 3 else { return nil }
                return String(normalized.dropLast(ending.count))
            }
            let matches = stems.contains { stem in
                let sound = Self.phonetic(stem.map { Self.transliteration[$0] ?? String($0) }.joined())
                return sound.first == key.first && abs(sound.count - key.count) <= limit
                    && (limit == 0 ? sound == key : Self.distance(sound, key) <= limit)
            }
            if matches { total += count }
            if total >= threshold { break }
        }
        return total
    }

    private static func distance(_ a: [Character], _ b: [Character]) -> Int {
        var previous = Array(0...b.count)
        for (i, ca) in a.enumerated() {
            var current = [i + 1]
            for (j, cb) in b.enumerated() {
                current.append(min(previous[j + 1] + 1, current[j] + 1, previous[j] + (ca == cb ? 0 : 1)))
            }
            previous = current
        }
        return previous[b.count]
    }
}
