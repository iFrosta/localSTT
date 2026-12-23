import Foundation

struct TranscriptHistory {
    let url: URL

    struct Entry: Decodable {
        let ts: String?
        let text: String
    }

    private func lines() throws -> [Substring] {
        do {
            return try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }

    func recent() throws -> [Entry] {
        let decoder = JSONDecoder()
        return Array(try lines().reversed().lazy.compactMap {
            try? decoder.decode(Entry.self, from: Data($0.utf8))
        }.prefix(100))
    }

    func prune(keeping setting: String?, now: Date = Date()) throws {
        let keep = setting ?? "7d"
        guard keep.hasSuffix("d"), let days = Int(keep.dropLast()), (1...3650).contains(days) else { return }
        let cutoff = now.addingTimeInterval(-Double(days) * 86400)
        let formatter = ISO8601DateFormatter()
        let decoder = JSONDecoder()
        let input = try lines()
        let kept = input.filter { line in
            // Preserve unrecognized rows and timestamps verbatim.
            guard let stamp = try? decoder.decode(Entry.self, from: Data(line.utf8)).ts,
                  let date = formatter.date(from: stamp) else { return true }
            return date >= cutoff
        }
        if kept.count != input.count {
            try kept.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
