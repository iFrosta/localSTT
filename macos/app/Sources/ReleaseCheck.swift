import Foundation

@MainActor
final class ReleaseCheck {
    static let downloadPage = URL(string: "https://github.com/918Ross/localSTT-macOS/releases/latest")!
    private let defaults: UserDefaults
    private var running = false
    init(_ defaults: UserDefaults = .standard) { self.defaults = defaults }

    func checkIfDue(force: Bool = false) async {
        guard !running, force || (defaults.object(forKey: "update_check_enabled") as? Bool ?? true) else { return }
        guard force || Date().timeIntervalSince1970 - defaults.double(forKey: "lastReleaseCheck") >= 86400 else { return }
        running = true
        defer { running = false }
        let url = URL(string: "https://api.github.com/repos/918Ross/localSTT-macOS/releases/latest")!
        do {
            var request = URLRequest(url: url, timeoutInterval: 8)
            request.setValue("LocalSTT-macOS", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode
            if code == 404 {
                defaults.removeObject(forKey: "newRelease")
            } else {
                guard code == 200, let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tag = json["tag_name"] as? String else { return }
                guard tag.hasPrefix("macos-v") else { return }
                let version = String(tag.dropFirst("macos-v".count))
                let installed = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
                if version.compare(installed, options: .numeric) == .orderedDescending {
                    defaults.set(tag, forKey: "newRelease")
                } else { defaults.removeObject(forKey: "newRelease") }
            }
            defaults.set(Date().timeIntervalSince1970, forKey: "lastReleaseCheck")
        } catch { /* Offline dictation remains available. */ }
    }
}
