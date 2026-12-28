import AppKit

@main
struct DictionaryTests {
    static func check(_ condition: Bool, _ message: String) {
        if !condition {
            FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
            exit(1)
        }
    }

    static func writeDictionary(_ directory: URL, terms: [String], auto: [String] = []) throws -> Data {
        let data = try JSONSerialization.data(withJSONObject: [
            "terms": terms, "auto_terms": auto, "replacements": ["кемі": "Kimi"], "extra": ["keep": true]
        ])
        try data.write(to: directory.appendingPathComponent("dictionary.json"))
        return data
    }

    static func writeHistory(_ directory: URL, rows: [(String, String)]) throws {
        var data = Data("invalid json\n".utf8)
        for (index, row) in rows.enumerated() {
            data.append(try JSONSerialization.data(withJSONObject: ["ts": row.0, "text": row.1]))
            if index < rows.count - 1 { data.append(10) }
        }
        try data.write(to: directory.appendingPathComponent("history.jsonl"))
    }

    @MainActor
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let fm = FileManager.default
        let now = Date()
        let clock = ISO8601DateFormatter()
        clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let recent = clock.string(from: now.addingTimeInterval(-5))
        let boundary = clock.string(from: now.addingTimeInterval(-7 * 86_400 + 1))
        let old = clock.string(from: now.addingTimeInterval(-7 * 86_400 - 1))
        let future = clock.string(from: now.addingTimeInterval(60))
        let bundle = root.appendingPathComponent("shipped-blocklist.txt")
        try Data("\u{feff}# bundled\nhaha*\nblocked[0-9]\n".utf8).write(to: bundle)
        let directory = root.appendingPathComponent("state")
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        let store = DictionaryStore(directory: directory, bundledBlocklist: bundle, bundledDictionary: nil)
        let original = try writeDictionary(directory, terms: ["Manual", "USB3", "Gone", "KIMI", "kimi", "BE", "Kube?"],
                                           auto: ["USB3", "Gone", "BE", "Dangling"])
        let sample = "Сначала Windows, SyncDev, BE, RPC, Zabral, Hahaha7, Blocked8. забрал забрал забрал"
        let rows = [(boundary, sample)] + Array(repeating: (recent, sample), count: 4)
            + [(recent, "USB3 USB3 Twice3 Twice3 Twice3"), (recent, "Twice3 Twice3 Twice3")]
            + Array(repeating: (old, "Old1 Old1"), count: 5)
            + Array(repeating: (future, "Future1 Future1"), count: 5)
            + [(recent, "Titlecase. Titlecase Titlecase\nTitlecase; Titlecase titlecase")]
        try writeHistory(directory, rows: rows)
        check(try store.update(now: now) == true, "planned changes written")
        let updated = try store.read().data
        check(updated["terms"] as? [String] == ["Manual", "KIMI", "kimi", "Kube?", "USB3", "BE", "RPC", "SyncDev", "Windows"],
              "manual order, automatic ranking, age, pronunciation and blocklist filters")
        check(updated["auto_terms"] as? [String] == ["USB3", "BE", "RPC", "SyncDev", "Windows"], "automatic tracking")
        check(updated["replacements"] as? [String: String] == ["кемі": "Kimi"], "preserved replacements")
        check((updated["extra"] as? [String: Bool])?["keep"] == true, "preserved unknown JSON")
        let backupFolder = directory.appendingPathComponent("dictionary-backups")
        let first = try fm.contentsOfDirectory(at: backupFolder, includingPropertiesForKeys: nil)
        check(first.count == 1, "one backup on first write")
        check(try Data(contentsOf: first[0]) == original, "backup preserves original bytes")

        _ = NSApplication.shared
        let pane = DictionaryPane(directory: directory)
        pane.refresh(russian: true)
        func labels(_ view: NSView) -> [String] {
            ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(labels)
        }
        let russianLabels = labels(pane)
        check(russianLabels.contains("Термины") && russianLabels.contains("RPC (автоматически)")
              && russianLabels.contains("кемі → Kimi"), "Russian pane renders terms and replacements")

        try store.remove(.term("KiMi"))
        try store.remove(.term("BE"))
        try store.remove(.term("Kube?"))
        try store.remove(.replacement("кемі"))
        let removed = try store.read().data
        check(removed["terms"] as? [String] == ["Manual", "USB3", "RPC", "SyncDev", "Windows"], "case-insensitive term removal")
        check(removed["auto_terms"] as? [String] == ["USB3", "RPC", "SyncDev", "Windows"], "removed automatic marker")
        check(removed["replacements"] as? [String: String] == [:], "removed replacement")
        let blocklist = try Data(contentsOf: directory.appendingPathComponent("dictionary-blocklist.txt"))

        check(blocklist == Data("\u{feff}# bundled\nhaha*\nblocked[0-9]\nkimi\nbe\nkube[?]\n".utf8), "bundled seeding and literal glob escaping")
        check(try store.update(now: now) == false, "blocked terms stay removed")
        let backups = try fm.contentsOfDirectory(at: backupFolder, includingPropertiesForKeys: nil)
        check(backups.count == 5, "distinct backups and no backup on unchanged update")
        let log = try String(contentsOf: directory.appendingPathComponent("dictionary-changes.log"), encoding: .utf8)
        check(log.contains("dropped Gone") && log.contains("added SyncDev") && log.contains("removed replacement by you"),
              "change log")

        let schedule = root.appendingPathComponent("schedule")
        try fm.createDirectory(at: schedule, withIntermediateDirectories: false)
        let scheduleStore = DictionaryStore(directory: schedule, bundledBlocklist: nil, bundledDictionary: nil)
        let initial = try writeDictionary(schedule, terms: [])
        let suite = "LocalSTT.DictionaryTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        func tick() {
            DictionaryPane.updateIfNeeded(directory: schedule, defaults: defaults)
            DictionaryStore.queue.sync {}
        }
        defaults.set(true, forKey: "dictionary_auto_update")
        defaults.set(true, forKey: "historyEnabled")
        tick() // No history yet. The first save must still be eligible.
        try writeHistory(schedule, rows: Array(repeating: (recent, "SyncDev SyncDev"), count: 3))
        defaults.set(false, forKey: "historyEnabled")
        tick()
        check(try scheduleStore.read().original == initial, "history flag required")
        defaults.set(true, forKey: "historyEnabled")
        defaults.set(false, forKey: "dictionary_auto_update")
        tick()
        check(try scheduleStore.read().original == initial, "auto-update flag required")
        defaults.set(true, forKey: "dictionary_auto_update")
        tick()
        check(try scheduleStore.read().data["terms"] as? [String] == ["SyncDev"], "first eligible update runs")
        try writeHistory(schedule, rows: Array(repeating: (recent, "Other3 Other3"), count: 3))
        tick()
        check(try scheduleStore.read().data["terms"] as? [String] == ["SyncDev"], "subsequent calls are throttled")

        _ = try writeDictionary(schedule, terms: [String(repeating: "x", count: 585)])
        check(try scheduleStore.update(now: now) == false, "existing full prompt prevents additions")

        let bad = Data("{busted".utf8)
        try bad.write(to: schedule.appendingPathComponent("dictionary.json"))
        do {
            _ = try scheduleStore.update(now: now)
            check(false, "invalid dictionary fails")
        } catch {
            check(try Data(contentsOf: schedule.appendingPathComponent("dictionary.json")) == bad, "invalid dictionary preserved")
        }

        for number in 0..<30 {
            let placeholder = backupFolder.appendingPathComponent(String(format: "dictionary-2000-%02d.json", number))
            try Data().write(to: placeholder)
        }
        try store.remove(.term("Manual"))
        let retained = try fm.contentsOfDirectory(at: backupFolder, includingPropertiesForKeys: nil)
        check(retained.count == 30, "retains only the 30 newest backups (found \(retained.count))")

        pane.refresh(russian: false)
        check(labels(pane).contains("Replacements") && labels(pane).contains("No replacements"),
              "English pane reflects removals")
        print("Dictionary tests passed")
    }
}
