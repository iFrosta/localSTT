import Foundation

enum RuntimeFile: String, CaseIterable {
    case cli, model
    case vad = "native_vad_path"

    var filename: String {
        switch self {
        case .cli: return "whisper-cli"
        case .model: return "ggml-large-v3-turbo-q5_0.bin"
        case .vad: return "ggml-silero-v5.1.2.bin"
        }
    }

    var bundlePath: String {
        (self == .cli ? "Contents/Helpers/" : "Contents/Resources/Models/") + filename
    }
}

struct RuntimePaths {
    let bundle: URL
    init(bundle: URL = Bundle.main.bundleURL) { self.bundle = bundle }

    func bundled(_ file: RuntimeFile) -> String? {
        guard bundle.pathExtension == "app" else { return nil }
        return bundle.appendingPathComponent(file.bundlePath).path
    }

    func path(_ file: RuntimeFile, in defaults: UserDefaults, model: String? = nil) -> String {
        if let custom = defaults.string(forKey: file.rawValue), !custom.isEmpty { return custom }
        if let path = bundled(file) { return path }
        // Standalone test tools and prototype builds can run outside an app bundle.
        switch file {
        case .cli: return "/opt/homebrew/bin/whisper-cli"
        case .model: return ""
        case .vad:
            let modelPath = model ?? path(.model, in: defaults)
            guard !modelPath.isEmpty else { return "" }
            return URL(fileURLWithPath: modelPath).deletingLastPathComponent().appendingPathComponent(file.filename).path
        }
    }

    func migratePrototype(in defaults: UserDefaults) {
        let marker = "didMigrateBundledRuntimeV1"
        guard !defaults.bool(forKey: marker) else { return }
        let fm = FileManager.default
        // A developer build without the DMG payload still uses the prototype runtime.
        guard RuntimeFile.allCases.allSatisfy({ file in
            guard let path = bundled(file), (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return false }
            return file == .cli ? fm.isExecutableFile(atPath: path) : fm.isReadableFile(atPath: path)
        }) else { return }

        let prototype = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/LocalSTT Prototype/Runtime")
        for file in RuntimeFile.allCases {
            guard let saved = defaults.string(forKey: file.rawValue) else { continue }
            let checkoutSuffix = "/macos/engine/.work/" + (file == .cli ? "build/bin/" : "models/") + file.filename
            let staleBundlePath = saved.hasSuffix("/LocalSTT.app/" + file.bundlePath) && !fm.fileExists(atPath: saved)
            if saved == prototype.appendingPathComponent(file.filename).path || saved.hasSuffix(checkoutSuffix)
                || staleBundlePath || saved == bundled(file) {
                defaults.removeObject(forKey: file.rawValue)
            }
        }
        defaults.set(true, forKey: marker)
    }
}
