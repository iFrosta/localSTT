import Foundation

struct Vocabulary: Decodable {
    let terms: [String]
    let replacements: [String: String]

    static func load() throws -> Self? {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let user = directory.appendingPathComponent("LocalSTT/dictionary.json")
        let path = FileManager.default.fileExists(atPath: user.path) ? user :
            Bundle.main.url(forResource: "dictionary", withExtension: "json")
        guard let path else { return nil }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: path))
    }

    func correct(_ text: String) -> String {
        let rules = replacements.filter { !$0.key.isEmpty }.sorted { $0.key.count > $1.key.count }
        guard !rules.isEmpty else { return text }
        let alternatives = rules.map { NSRegularExpression.escapedPattern(for: $0.key) }.joined(separator: "|")
        guard let regex = try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}_])(?:" + alternatives + ")(?![\\p{L}\\p{N}_])", options: .caseInsensitive) else { return text }
        let string = text as NSString
        let result = NSMutableString(string: text)
        for match in regex.matches(in: text, range: NSRange(location: 0, length: string.length)).reversed() {
            let word = string.substring(with: match.range)
            if let rule = rules.first(where: { $0.key.caseInsensitiveCompare(word) == .orderedSame }) {
                result.replaceCharacters(in: match.range, with: rule.value)
            }
        }
        return result as String
    }
}
