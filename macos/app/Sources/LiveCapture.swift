import Foundation

/// One recording's live session. Focus checks and delivery are synchronous on the main actor.
@MainActor
final class LiveCapture {
    enum FinalDelivery: Equatable {
        case none
        case insert(String)
        case clipboard(String)
    }

    private enum State {
        case ready, running, stopped, cancelled, finished
    }

    private static let sampleRate = Int64(AudioCaptureWAVWriter.sampleRate)
    private static let minimumFrames = sampleRate / 2
    private static let windowFrames = 25 * sampleRate
    private static let closingPunctuation = ",.!?…:;)]}»”’"

    private let snapshot: @Sendable (URL, Int64, Int64) throws -> Range<Int64>
    private let cli: String
    private var pendingEllipsis = false
    private var continued: String?
    private let prompt: String
    private let model: String
    private var language: String
    private let beamSize: Int
    private let threads: Int
    private let useGPU: Bool
    private let intervalNanoseconds: UInt64
    private let canDeliver: () -> Bool
    private let onConfirmed: (String) -> Bool
    private var state = State.ready
    private var clipboardOnly = false
    private var task: Task<Void, Never>?
    private var child: Process?
    private var cursor: Int64 = 0
    private var lastWindow: Range<Int64>?
    private var previous: [LiveWhisperWord] = []
    private var inserted = ""
    #if LOCALSTT_SIMULATION
    var measureConfirmation: ((Double) -> Void)?
    #endif

    convenience init(capture: AudioCapture, cli: String, model: String, language: String = "auto",
                     beamSize: Int = 5, threads: Int = 4, interval: TimeInterval = 2,
                     useGPU: Bool = UserDefaults.standard.string(forKey: "device") != "cpu",
                     prompt: String = "", canDeliver: @escaping () -> Bool, onConfirmed: @escaping (String) -> Bool) {
        self.init(snapshot: { try capture.snapshot(to: $0, fromFrame: $1, maxFrames: $2) },
                  cli: cli, model: model, language: language, beamSize: beamSize, threads: threads,
                  interval: interval, useGPU: useGPU, prompt: prompt, canDeliver: canDeliver, onConfirmed: onConfirmed)
    }

    init(snapshot: @escaping @Sendable (URL, Int64, Int64) throws -> Range<Int64>,
         cli: String, model: String, language: String = "auto", beamSize: Int = 5, threads: Int = 4,
         interval: TimeInterval = 2, useGPU: Bool = true,
         prompt: String = "", canDeliver: @escaping () -> Bool, onConfirmed: @escaping (String) -> Bool) {
        self.snapshot = snapshot
        self.prompt = prompt
        self.cli = cli
        self.model = model
        self.language = language
        self.beamSize = beamSize
        self.threads = threads
        self.useGPU = useGPU
        intervalNanoseconds = UInt64((interval.isFinite ? min(3600, max(0.01, interval)) : 2) * 1_000_000_000)
        self.canDeliver = canDeliver
        self.onConfirmed = onConfirmed
    }

    func start() {
        guard state == .ready, !clipboardOnly else { return }
        state = .running
        task = Task { [weak self, intervalNanoseconds] in
            while !Task.isCancelled {
                guard await self?.poll() == true else { return }
                try? await Task.sleep(nanoseconds: intervalNanoseconds)
            }
        }
    }

    func stop() {
        guard state == .running || state == .ready else { return }
        state = .stopped
        stopPolling()
    }

    func cancel() {
        guard state != .finished else { return }
        state = .cancelled
        stopPolling()
    }

    func focusLost() {
        clipboardOnly = true
        stopPolling()
    }

    func finish(_ fullText: String) -> FinalDelivery {
        guard state != .cancelled, state != .finished else { return .none }
        state = .finished
        stopPolling()
        let trimmed = fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = Self.normalizePauses(trimmed)
        let full = inserted.isEmpty ? trimmed : normalized.text + (normalized.pending ? "." : "")
        guard !trimmed.isEmpty else { return .none }
        guard !clipboardOnly, canDeliver(), !clipboardOnly,
              let suffix = Self.suffix(of: full, after: inserted) else {
            return .clipboard(trimmed)
        }
        return suffix.isEmpty ? .none : .insert(suffix)
    }

    private func stopPolling() {
        task?.cancel()
        task = nil
        if let child, child.isRunning { child.terminate() }
        child = nil
    }

    private func mayPoll() -> Bool {
        guard state == .running, !clipboardOnly, !Task.isCancelled else { return false }
        if !canDeliver() { focusLost() }
        return state == .running && !clipboardOnly && !Task.isCancelled
    }

    private func poll() async -> Bool {
        guard mayPoll() else { return false }
        do {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("LocalSTT-Live-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let wav = directory.appendingPathComponent("live.wav")
            let start = cursor
            // Reserve fresh audio for the confirming pass even when capture is
            // already more than a full window ahead of the live cursor.
            let limit = lastWindow?.lowerBound == start ? Self.windowFrames : Self.windowFrames - Self.sampleRate
            let frames = try await Task.detached(priority: .utility) { [snapshot] in
                try snapshot(wav, start, limit)
            }.value
            guard mayPoll() else { return false }
            guard frames.count >= Self.minimumFrames else { return true }
            // If two hypotheses still disagree at the cap, leave the unconfirmed
            // suffix to finish() rather than inserting beyond a gap.
            guard frames != lastWindow else { return frames.count < Self.windowFrames }
            lastWindow = frames
            defer { child = nil }
            let data = try await recognize(wav: wav)
            guard mayPoll() else { return false }
            let duration = Double(frames.count) / Double(Self.sampleRate)
            let hypothesis = try LiveWhisperWord.hypothesis(data, duration: duration)
            let words = hypothesis.words
            if language == "auto", !words.isEmpty, let detected = hypothesis.language, !detected.isEmpty {
                language = detected
            }
            if words.isEmpty, previous.isEmpty, frames.count == Self.windowFrames {
                // Allow dictation to start after a long pause. Retain the trailing
                // second in case speech began at the snapshot boundary.
                cursor = frames.upperBound - Self.sampleRate
            }
            let quiet = try await Task.detached(priority: .utility) { try LivePauses(wav: wav) }.value
            guard mayPoll() else { return false }
            confirm(words, in: frames, duration: duration, quiet: quiet, atTail: frames.count < limit)
            return state == .running && !clipboardOnly
        } catch {
            // The caller still owns the full recognition pass.
            return false
        }
    }

    private func recognize(wav: URL) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let prefix = wav.deletingPathExtension()
            let output = prefix.appendingPathExtension("json")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: cli)
            process.environment = LanguagePolicy.environment(UserDefaults.standard.stringArray(forKey: "allowed_languages") ?? ["en", "ru"])
            process.arguments = ["-m", model, "-f", wav.path, "-l", language, "-ojf", "-of", prefix.path,
                                 "-bs", String(beamSize), "-t", String(threads)]
            let context = [prompt, String(inserted.suffix(2000))].filter { !$0.isEmpty }.joined(separator: " ")
            if !context.isEmpty { process.arguments? += ["--prompt", context] }
            // Use raw audio for token offsets: Silero changes their time base.
            if !useGPU { process.arguments?.append("-ng") }
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { process in
                continuation.resume(with: Result {
                    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
                        throw LiveWhisperWord.ParseError.cliFailure
                    }
                    return try Data(contentsOf: output)
                })
            }
            do {
                try process.run()
                child = process
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    private func confirm(_ words: [LiveWhisperWord], in frames: Range<Int64>, duration: TimeInterval,
                         quiet: LivePauses, atTail: Bool) {
        let stable = zip(previous, words).prefix {
            $0.text.caseInsensitiveCompare($1.text) == .orderedSame
        }.count
        previous = words
        guard stable > 0 else { return }

        var count = 0
        var cut: Double?
        var clauseCut = 0
        var clauseTime: Double?
        var pauseCut = 0
        var pauseTime: Double?
        for i in 0..<stable {
            let word = words[i]
            let next = i + 1
            let clause = word.text.last.map { ",;:".contains($0) } == true
            let pause = quiet.longest(from: word.end - 0.3,
                                      to: next < words.count ? words[next].start + 0.3 : duration)
            if word.endsSentence && (next < words.count || (atTail && quiet.trailing >= 0.65)) {
                count = next
                cut = pause.flatMap { $0.duration >= 0.04 ? $0.middle : nil }
            } else if next < stable, !clause, words[next].startsCapital, let pause, pause.duration >= 0.15 {
                count = next
                cut = pause.middle
            }
            if next < stable, let pause, pause.duration >= 0.1 {
                pauseCut = next
                pauseTime = pause.middle
                if clause { clauseCut = next; clauseTime = pause.middle }
            }
        }
        var midSentence = false
        if count == 0, atTail, quiet.trailing >= 1.5, stable == words.count {
            count = stable
        }
        if count == 0, duration >= 20 {
            midSentence = true
            if clauseCut > 0 { count = clauseCut; cut = clauseTime }
            else if pauseCut > 0 { count = pauseCut; cut = pauseTime }
            else { count = stable > 1 ? stable - 1 : (duration >= 25 ? 1 : 0) }
        }
        guard count > 0, mayPoll() else { return }
        let spoken = words[count - 1].end
        let nextStart = count < words.count ? words[count].start : duration
        let seconds = min(duration, max(spoken, cut ?? (spoken + nextStart) / 2))
        let end = frames.lowerBound + Int64((seconds * Double(Self.sampleRate)).rounded())
        guard end > cursor else { return }
        var parts = words.prefix(count).map(\.text)
        if let continued, continued.caseInsensitiveCompare(parts[0]) == .orderedSame { parts[0] = continued }
        let normalized = Self.normalizePauses(parts.joined(separator: " "))
        continued = (midSentence || normalized.pending) && count < words.count ? words[count].text : nil
        let phrase = normalized.text
        let attaches = phrase.first.map { Self.closingPunctuation.contains($0) } ?? false
        var delta = pendingEllipsis && LiveWhisperWord.startsCapital(parts[0][...]) ? "." : ""
        if !phrase.isEmpty {
            if !inserted.isEmpty && !attaches { delta += " " }
            delta += phrase
        }
        pendingEllipsis = normalized.pending
        guard delta.isEmpty || onConfirmed(delta) else {
            focusLost()
            return
        }
        #if LOCALSTT_SIMULATION
        if !delta.isEmpty { measureConfirmation?(Double(frames.lowerBound) / Double(Self.sampleRate) + spoken) }
        #endif
        inserted += delta
        cursor = min(end, frames.upperBound)
        previous = Array(words.dropFirst(count))
    }

    // A hesitation inside a phrase becomes a space. Defer a trailing ellipsis
    // until the following word supplies its case, so delivered text stays immutable.
    private static func normalizePauses(_ input: String) -> (text: String, pending: Bool) {
        var rest = input[...]
        var result = ""
        while let mark = rest.firstIndex(where: { $0 == "." || $0 == "…" }) {
            result += rest[..<mark]
            var index = mark
            var dots = 0
            while index < rest.endIndex, rest[index] == "." || rest[index] == "…" {
                dots += rest[index] == "." ? 1 : 3
                rest.formIndex(after: &index)
                while index < rest.endIndex, " \t ".contains(rest[index]) { rest.formIndex(after: &index) }
            }
            if dots < 3 { result += rest[mark..<index] }
            rest = rest[index...]
            guard dots >= 3 else { continue }
            while let last = result.last, " \t ".contains(last) { result.removeLast() }
            guard let last = result.last, !last.isNewline else { continue }
            let needsPeriod = !",.!?:;".contains(last)
            guard let first = rest.first else { return (result, needsPeriod) }
            let nextWord = rest.prefix(while: { !$0.isWhitespace })
            if needsPeriod && (first.isNewline || LiveWhisperWord.startsCapital(nextWord)) { result += "." }
            if !first.isNewline && !closingPunctuation.contains(first) { result += " " }
        }
        result += rest
        return (result, false)
    }

    private static func suffix(of full: String, after inserted: String) -> String? {
        var index = full.startIndex
        var position = inserted.startIndex
        while position != inserted.endIndex {
            guard index != full.endIndex else { return nil }
            if inserted[position].isWhitespace, full[index].isWhitespace {
                while position != inserted.endIndex, inserted[position].isWhitespace {
                    inserted.formIndex(after: &position)
                }
                while index != full.endIndex, full[index].isWhitespace { full.formIndex(after: &index) }
            } else {
                guard inserted[position] == full[index] else { return nil }
                inserted.formIndex(after: &position)
                full.formIndex(after: &index)
            }
        }
        if !inserted.isEmpty, index != full.endIndex,
           !full[index].isWhitespace, !full[index].isPunctuation { return nil }
        return String(full[index...])
    }
}

/// whisper-cli's full JSON supplies BPE tokens. Whitespace starts a new word;
/// punctuation and split tokens (including contractions) stay with their word.
struct LiveWhisperWord: Equatable {
    let text: String
    var start: TimeInterval = 0
    let end: TimeInterval

    var endsSentence: Bool {
        text.reversed().drop(while: { "\"'”’»)]}".contains($0) }).first.map { ".!?…".contains($0) } == true
    }

    var startsCapital: Bool { Self.startsCapital(text[...]) }

    static func startsCapital(_ word: Substring) -> Bool {
        let bare = word.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“‘«([{,.!?;:"))
            .replacingOccurrences(of: "’", with: "'")
        return bare.first?.isUppercase == true && !["I", "I'm", "I'll", "I've", "I'd"].contains(bare)
    }

    enum ParseError: Error { case invalidTokens, cliFailure }

    private struct Output: Decodable {
        struct Result: Decodable { let language: String? }
        let result: Result?
        let transcription: [Segment]
    }

    private struct Segment: Decodable {
        let text: String
        let tokens: [Token]
    }

    private struct Token: Decodable {
        struct Offsets: Decodable { let from: Int; let to: Int }
        let text: String
        let offsets: Offsets?
    }

    static func decode(_ data: Data, duration: TimeInterval) throws -> [Self] {
        try hypothesis(data, duration: duration).words
    }

    static func hypothesis(_ data: Data, duration: TimeInterval) throws -> (words: [Self], language: String?) {
        let output = try JSONDecoder().decode(Output.self, from: data)
        var words: [Self] = []
        for segment in output.transcription {
            let tokens = segment.tokens.filter { !($0.text.hasPrefix("[_") && $0.text.hasSuffix("]")) }
            let compact: (String) -> String = { String($0.filter { !$0.isWhitespace }) }
            guard compact(tokens.map(\.text).joined()) == compact(segment.text) else {
                throw ParseError.invalidTokens
            }
            var word = ""
            var start: TimeInterval?
            var end: TimeInterval?
            func appendWord() throws {
                guard !word.isEmpty else { return }
                guard let end, end >= (words.last?.end ?? 0) else { throw ParseError.invalidTokens }
                words.append(Self(text: word, start: start ?? end, end: end))
            }
            for token in tokens {
                if token.text.first?.isWhitespace == true {
                    try appendWord()
                    word = ""
                    start = nil
                    end = nil
                }
                let text = token.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                word += text
                if let time = token.offsets {
                    let tokenEnd = Double(time.to) / 1000
                    guard time.from >= 0, time.to >= time.from, tokenEnd <= duration + 0.05 else {
                        throw ParseError.invalidTokens
                    }
                    if time.to > time.from {
                        if start == nil { start = Double(time.from) / 1000 }
                        end = max(end ?? 0, min(tokenEnd, duration))
                    }
                }
            }
            try appendWord()
        }
        return (words, output.result?.language)
    }
}

/// AudioCaptureWAVWriter emits a 44-byte header followed by mono 16 kHz PCM16.
private struct LivePauses {
    private let quiet: [Bool]
    let trailing: Double

    init(wav: URL) throws {
        let data = try Data(contentsOf: wav)
        guard data.starts(with: "RIFF".utf8), data.count >= 44 else { throw LiveWhisperWord.ParseError.invalidTokens }
        let levels: [Double] = data.withUnsafeBytes { bytes in
            var levels: [Double] = []
            for block in 0..<((bytes.count - 44) / 640) {
                var energy = 0.0
                for sample in 0..<320 {
                    let offset = 44 + block * 640 + sample * 2
                    let raw = bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self)
                    let amplitude = Double(Int16(littleEndian: raw)) / 32768
                    energy += amplitude * amplitude
                }
                levels.append(sqrt(energy / 320))
            }
            return levels
        }
        let sorted = levels.sorted()
        let threshold = max(0.008, sorted.isEmpty ? 0 : sorted[sorted.count * 9 / 10] * 0.1)
        quiet = levels.map { $0 < threshold }
        trailing = Double(quiet.reversed().prefix(while: { $0 }).count) * 0.02
    }

    func longest(from: Double, to: Double) -> (duration: Double, middle: Double)? {
        let first = max(0, Int(from / 0.02))
        let last = min(quiet.count, Int(to / 0.02) + 1)
        guard first < last else { return nil }
        var length = 0, best = 0, end = first
        for i in first..<last {
            length = quiet[i] ? length + 1 : 0
            if length > best { best = length; end = i + 1 }
        }
        return best == 0 ? nil : (Double(best) * 0.02, Double(2 * end - best) * 0.01)
    }
}
