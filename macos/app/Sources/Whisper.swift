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

    static func allowedLanguages(in defaults: UserDefaults = .standard) -> [String] {
        defaults.stringArray(forKey: "allowed_languages")
            ?? defaults.string(forKey: "allowed_languages")?.components(separatedBy: ",")
            ?? ["auto", "en", "ru"]
    }

    private static let automaticLanguages: Set<String> = ["", "auto", "detect", "autodetect"]

    private static func normalizedLanguage(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func languageArgument(_ requested: String) -> String {
        let language = normalizedLanguage(requested)
        return automaticLanguages.contains(language) ? "auto" : language
    }

    static func promptArguments(vocabulary: Vocabulary?, language: String) -> [String] {
        guard let prompt = vocabulary?.initialPrompt(language: language), !prompt.isEmpty else { return [] }
        return ["--prompt", prompt, "--carry-initial-prompt"]
    }

    static func run(cli: String, model: String, wav: URL, language: String = "auto", beamSize: Int = 5, threads: Int = 4,
                    completion: @escaping (Result<String, Error>) -> Void) throws -> Process {
        let attempt = try prepare(cli: cli, model: model, wav: wav, language: language, beamSize: beamSize,
                                  threads: threads, defaults: .standard, allowed: nil)
        let child = attempt.process { result in
            let output = result.flatMap { text in Result { try finalizeTranscript(text, vocabulary: attempt.vocabulary) } }
            DispatchQueue.main.async { completion(output) }
        }
        try child.run()
        return child
    }

    final class Job {
        private let lock = NSLock()
        private var child: Process?
        private var cancelled = false

        func cancel() {
            lock.withLock {
                cancelled = true
                if let child, child.isRunning { child.terminate() }
            }
        }

        fileprivate func start(_ process: Process) throws {
            try lock.withLock {
                guard !cancelled else { throw CancellationError() }
                try process.run()
                child = process
            }
        }

        fileprivate func finish(_ result: Result<String, Error>, completion: @escaping (Result<String, Error>) -> Void) {
            DispatchQueue.main.async {
                let cancelled = self.lock.withLock {
                    self.child = nil
                    return self.cancelled
                }
                completion(cancelled ? .failure(CancellationError()) : result)
            }
        }
    }

    static func runJob(cli: String, model: String, wav: URL, language: String = "auto", beamSize: Int = 5, threads: Int = 4,
                       allowedLanguages: [String]? = nil, defaults: UserDefaults = .standard,
                       completion: @escaping (Result<String, Error>) -> Void) throws -> Job {
        let attempt = try prepare(cli: cli, model: model, wav: wav, language: language, beamSize: beamSize,
                                  threads: threads, defaults: defaults, allowed: allowedLanguages)
        let job = Job()
        let child = attempt.process { result in
            let text: String
            do { text = try result.get() }
            catch {
                job.finish(.failure(error), completion: completion)
                return
            }
            let collapsed = collapseRepeats(text)
            let fallback = Result { try finalizeCollapsedTranscript(collapsed, vocabulary: attempt.vocabulary) }
            guard collapsed != text else {
                job.finish(fallback, completion: completion)
                return
            }
            do {
                try job.start(attempt.process(retry: true) { retryResult in
                    if case .success(let retryText) = retryResult, collapseRepeats(retryText) == retryText,
                       let output = try? finalizeTranscript(retryText, vocabulary: attempt.vocabulary) {
                        job.finish(.success(output), completion: completion)
                    } else {
                        job.finish(fallback, completion: completion)
                    }
                })
            } catch {
                job.finish(fallback, completion: completion)
            }
        }
        try job.start(child)
        return job
    }

    private struct Attempt {
        let executable: URL
        let wav: URL
        let model: String
        let language: String
        let environment: [String: String]
        let beamSize: Int
        let threads: Int
        let runtime: [String]
        let vocabulary: Vocabulary?

        func process(retry: Bool = false, onExit: @escaping (Result<String, Error>) -> Void) -> Process {
            let prefix = wav.deletingLastPathComponent().appendingPathComponent("transcript-" + UUID().uuidString)
            let output = prefix.appendingPathExtension("txt")
            let child = Process()
            child.executableURL = executable
            child.environment = environment
            child.arguments = ["-m", model, "-f", wav.path, "-l", language, "-otxt", "-of", prefix.path,
                               "-bs", String(beamSize), "-t", String(threads), "--suppress-nst"]
                + runtime + Whisper.promptArguments(vocabulary: vocabulary, language: language)
            if retry { child.arguments! += ["--temperature", "0.4", "-bo", "1"] }
            child.standardInput = FileHandle.nullDevice
            child.standardOutput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            child.terminationHandler = { process in
                let result = Result {
                    guard process.terminationStatus == 0 else {
                        throw Failure("whisper-cli exited with code \(process.terminationStatus). Check the model and CLI.")
                    }
                    return try String(contentsOf: output, encoding: .utf8)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                try? FileManager.default.removeItem(at: output)
                onExit(result)
            }
            return child
        }
    }

    private static func prepare(cli: String, model: String, wav: URL, language: String, beamSize: Int, threads: Int,
                                defaults: UserDefaults, allowed: [String]?) throws -> Attempt {
        try validate(cli: cli, model: model)
        let candidates = allowed ?? allowedLanguages(in: defaults)
        let language = languageArgument(language)
        let environment = LanguagePolicy.environment(language == "auto" ? candidates : [])
        return Attempt(executable: URL(fileURLWithPath: cli), wav: wav, model: model, language: language,
                       environment: environment, beamSize: beamSize, threads: threads,
                       runtime: try runtimeArguments(model: model, defaults: defaults),
                       vocabulary: try Vocabulary.load())
    }

    static func finalizeTranscript(_ text: String, vocabulary: Vocabulary? = nil) throws -> String {
        try finalizeCollapsedTranscript(collapseRepeats(text), vocabulary: vocabulary)
    }

    private static func finalizeCollapsedTranscript(_ text: String, vocabulary: Vocabulary?) throws -> String {
        let output = normalizeEllipses(vocabulary?.correct(text) ?? text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !output.isEmpty else { throw Failure("No speech recognized.") }
        return output
    }

    static func collapseRepeats(_ text: String) -> String {
        let characters = Array(text)
        let minimumCopies = 6
        var output = String()
        var start = 0
        while start < characters.count {
            let longest = min(30, (characters.count - start) / minimumCopies)
            var copied = false
            if longest > 0 {
                for length in 1...longest where characters[start] == characters[start + length] {
                    let unit = characters[start..<(start + length)]
                    guard unit.contains(where: \.isLetter) else { continue }
                    var end = start + length
                    while end + length <= characters.count, characters[end..<(end + length)].elementsEqual(unit) {
                        end += length
                    }
                    guard end - start >= length * minimumCopies else { continue }
                    output.append(contentsOf: unit)
                    start = end
                    copied = true
                    break
                }
            }
            if !copied {
                output.append(characters[start])
                start += 1
            }
        }
        return output
    }

    static func normalizeEllipses(_ text: String) -> String {
        let spaces: Set<Character> = [" ", "\t", "\u{00a0}"]
        let dots: Set<Character> = [".", "…"]
        let punctuation = ",.!?:;)]}»”"
        let sentencePunctuation = ",.!?:;"
        var remainder = text[...]
        var output = String()
        while let mark = remainder.firstIndex(where: { dots.contains($0) }) {
            output.append(contentsOf: remainder[..<mark])
            let start = mark
            var end = start
            var count = 0
            while end < remainder.endIndex, dots.contains(remainder[end]) {
                count += remainder[end] == "." ? 1 : 3
                remainder.formIndex(after: &end)
                while end < remainder.endIndex, spaces.contains(remainder[end]) {
                    remainder.formIndex(after: &end)
                }
            }
            if count < 3 { output.append(contentsOf: remainder[start..<end]) }
            remainder = remainder[end...]
            guard count >= 3 else { continue }
            while let last = output.last, spaces.contains(last) { output.removeLast() }
            guard let last = output.last, !last.isNewline else { continue }
            let next = remainder.first
            if !sentencePunctuation.contains(last), next == nil || next?.isNewline == true || startsWithCapital(remainder) {
                output.append(".")
            }
            if let next, !next.isNewline, !punctuation.contains(next) { output.append(" ") }
        }
        output.append(contentsOf: remainder)
        return output
    }

    private static func startsWithCapital(_ text: Substring) -> Bool {
        let opening = "\"'“‘«([{"
        let word = text.drop(while: { opening.contains($0) })
        guard word.first?.isUppercase == true else { return false }
        let first = word.prefix { !$0.isWhitespace && !",.!?;:)]}»”".contains($0) }
            .replacingOccurrences(of: "’", with: "'")
        return !["I", "I'm", "I'll", "I've", "I'd"].contains(first)
    }
}
