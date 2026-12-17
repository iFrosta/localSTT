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
    private let model: String
    private let language: String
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

    convenience init(capture: AudioCapture, cli: String, model: String, language: String = "auto",
                     beamSize: Int = 5, threads: Int = 4, interval: TimeInterval = 2,
                     useGPU: Bool = UserDefaults.standard.string(forKey: "device") != "cpu",
                     canDeliver: @escaping () -> Bool, onConfirmed: @escaping (String) -> Bool) {
        self.init(snapshot: { try capture.snapshot(to: $0, fromFrame: $1, maxFrames: $2) },
                  cli: cli, model: model, language: language, beamSize: beamSize, threads: threads,
                  interval: interval, useGPU: useGPU, canDeliver: canDeliver, onConfirmed: onConfirmed)
    }

    init(snapshot: @escaping @Sendable (URL, Int64, Int64) throws -> Range<Int64>,
         cli: String, model: String, language: String = "auto", beamSize: Int = 5, threads: Int = 4,
         interval: TimeInterval = 2, useGPU: Bool = true,
         canDeliver: @escaping () -> Bool, onConfirmed: @escaping (String) -> Bool) {
        self.snapshot = snapshot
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
        let full = fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !full.isEmpty else { return .none }
        guard !clipboardOnly, canDeliver(), !clipboardOnly,
              let suffix = Self.suffix(of: full, after: inserted) else {
            return .clipboard(full)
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
            let words = try LiveWhisperWord.decode(data, duration: duration)
            if words.isEmpty, previous.isEmpty, frames.count == Self.windowFrames {
                // Allow dictation to start after a long pause. Retain the trailing
                // second in case speech began at the snapshot boundary.
                cursor = frames.upperBound - Self.sampleRate
            }
            confirm(words, in: frames, duration: duration)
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
            process.arguments = ["-m", model, "-f", wav.path, "-l", language, "-ojf", "-of", prefix.path,
                                 "-bs", String(beamSize), "-t", String(threads)]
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

    private func confirm(_ words: [LiveWhisperWord], in frames: Range<Int64>, duration: TimeInterval) {
        let stable = zip(previous, words).prefix {
            $0.text == $1.text && abs($0.end - $1.end) < 0.35
        }.count
        previous = words
        // Leave the current last word mutable until two passes agree and there is room after it.
        let trailingPause = words.last.map { duration - $0.end >= 0.65 } ?? false
        let count = min(stable, trailingPause ? words.count : max(0, words.count - 1))
        guard count > 0 else { return }

        let end = frames.lowerBound + Int64((words[count - 1].end * Double(Self.sampleRate)).rounded())
        guard end > cursor, mayPoll() else { return }
        let phrase = words.prefix(count).map(\.text).joined(separator: " ")
        let attaches = phrase.first.map { Self.closingPunctuation.contains($0) } ?? false
        let delta = inserted.isEmpty || attaches ? phrase : " " + phrase
        guard onConfirmed(delta) else {
            focusLost()
            return
        }
        inserted += delta
        cursor = min(end, frames.upperBound)
        previous = []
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
    let end: TimeInterval

    enum ParseError: Error { case invalidTokens, cliFailure }

    private struct Output: Decodable {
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
        let output = try JSONDecoder().decode(Output.self, from: data)
        var words: [Self] = []
        for segment in output.transcription {
            let tokens = segment.tokens.filter { !($0.text.hasPrefix("[_") && $0.text.hasSuffix("]")) }
            let compact: (String) -> String = { String($0.filter { !$0.isWhitespace }) }
            guard compact(tokens.map(\.text).joined()) == compact(segment.text) else {
                throw ParseError.invalidTokens
            }
            var word = ""
            var end: TimeInterval?
            func appendWord() throws {
                guard !word.isEmpty else { return }
                guard let end, end >= (words.last?.end ?? 0) else { throw ParseError.invalidTokens }
                words.append(Self(text: word, end: end))
            }
            for token in tokens {
                if token.text.first?.isWhitespace == true {
                    try appendWord()
                    word = ""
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
                        end = max(end ?? 0, min(tokenEnd, duration))
                    }
                }
            }
            try appendWord()
        }
        return words
    }
}
