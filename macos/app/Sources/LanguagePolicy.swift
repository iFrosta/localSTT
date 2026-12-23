import Foundation

enum LanguagePolicy {
    static func environment(_ allowed: [String]) -> [String: String] {
        var seen = Set<String>()
        let codes = allowed.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !["", "auto", "detect", "autodetect"].contains($0) && seen.insert($0).inserted }
        var env = ProcessInfo.processInfo.environment
        env["LOCALSTT_ALLOWED_LANGUAGES"] = codes.isEmpty ? nil : codes.joined(separator: ",")
        return env
    }
}
