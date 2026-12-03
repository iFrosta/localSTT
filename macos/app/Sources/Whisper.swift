import Foundation

enum Whisper {
    static func validate(cli: String, model: String) throws {
        let fm = FileManager.default
        for path in [cli, model] {
            var directory: ObjCBool = false
            guard path.hasPrefix("/"), fm.fileExists(atPath: path, isDirectory: &directory),
                  !directory.boolValue else { throw Failure("Choose an existing file for the CLI and model.") }
        }
        guard fm.isExecutableFile(atPath: cli), fm.isReadableFile(atPath: model) else {
            throw Failure("Check executable permission on the CLI and read access to the model.")
        }
    }

    static func runtimeArguments(model: String, defaults: UserDefaults = .standard) throws -> [String] {
        var result = defaults.string(forKey: "device") == "cpu" ? ["-ng"] : []
        let vad = RuntimePaths().path(.vad, in: defaults, model: model)
        let readable = FileManager.default.isReadableFile(atPath: vad)
        if (defaults.object(forKey: "vad_filter") as? Bool ?? readable) {
            guard readable else { throw Failure("Choose a readable Silero VAD model or disable voice filtering.") }
            result += ["--vad", "-vm", vad]
        }
        return result
    }

    static func run(cli: String, model: String, wav: URL, language: String = "auto", beamSize: Int = 5, threads: Int = 4,
                    completion: @escaping (Result<String, Error>) -> Void) throws -> Process {
        try validate(cli: cli, model: model)
        let prefix = wav.deletingLastPathComponent().appendingPathComponent("transcript")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: cli)
        process.arguments = ["-m", model, "-f", wav.path, "-l", language, "-otxt", "-of", prefix.path, "-bs", String(beamSize), "-t", String(threads)]
        process.arguments! += try runtimeArguments(model: model)
        let vocabulary = try Vocabulary.load()
        if let terms = vocabulary?.terms, !terms.isEmpty { process.arguments! += ["--prompt", terms.joined(separator: ", ")] }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { child in
            let result = Result<String, Error> {
                guard child.terminationStatus == 0 else {
                    throw Failure("whisper-cli exited with code \(child.terminationStatus). Check the model and CLI.")
                }
                let text = try String(contentsOf: prefix.appendingPathExtension("txt"), encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { throw Failure("No speech recognized.") }
                return vocabulary?.correct(text) ?? text
            }
            DispatchQueue.main.async { completion(result) }
        }
        try process.run()
        return process
    }
}
