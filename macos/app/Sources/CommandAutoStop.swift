import Foundation

/// One instance per command recording. Lifecycle and recognition callbacks run on the main queue.
final class CommandAutoStop {
    private let snapshot: (URL) throws -> TimeInterval
    private let modes: DictationModes
    private let cli: String
    private let model: String
    private let defaults: UserDefaults
    private let onStop: () -> Void
    private let worker = DispatchQueue(label: "LocalSTT.CommandAutoStop.snapshot")
    private var generation: UUID?
    private var probe: Process?
    private var timer: DispatchSourceTimer?
    private var reading = false

    convenience init(capture: AudioCapture, modes: DictationModes, cli: String, model: String,
                     defaults: UserDefaults = .standard, onStop: @escaping () -> Void) {
        self.init(snapshot: capture.snapshot(to:), modes: modes, cli: cli, model: model,
                  defaults: defaults, onStop: onStop)
    }

    init(snapshot: @escaping (URL) throws -> TimeInterval, modes: DictationModes, cli: String, model: String,
         defaults: UserDefaults = .standard, onStop: @escaping () -> Void) {
        self.snapshot = snapshot
        self.modes = modes
        self.cli = cli
        self.model = model
        self.defaults = defaults
        self.onStop = onStop
    }

    private func setting(_ key: String, _ fallback: Double, _ range: ClosedRange<Double>) -> Double {
        guard let value = defaults.object(forKey: key) as? Double, value.isFinite else { return fallback }
        return max(range.lowerBound, min(value, range.upperBound))
    }

    func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard generation == nil, defaults.object(forKey: "command_auto_stop") as? Bool ?? true else { return }
        let id = UUID()
        generation = id
        let interval = setting("command_poll_seconds", 0.9, 0.2...10)
        let duration = setting("command_listen_timeout_seconds", 15, 1...300)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        self.timer = timer
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in self?.poll(id) }
        timer.resume()
        // A stalled microphone or CLI must not extend the listening deadline.
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in self?.finish(id) }
    }

    func cancel() {
        dispatchPrecondition(condition: .onQueue(.main))
        generation = nil
        timer?.cancel()
        timer = nil
        reading = false
        if let probe, probe.isRunning { probe.terminate() }
        probe = nil
    }

    private func finish(_ id: UUID) {
        guard generation == id else { return }
        cancel()
        onStop()
    }

    private func poll(_ id: UUID) {
        guard generation == id, !reading else { return }
        reading = true
        let threshold = setting("command_silence_rms", 0.008, 0...1)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LocalSTT-command-" + UUID().uuidString)
        let wav = folder.appendingPathComponent("probe.wav")
        worker.async { [weak self, snapshot] in
            let sample = Result {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                let duration = try snapshot(wav)
                return (duration, try Self.trailingSilence(wav, threshold: threshold))
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == id else {
                    try? FileManager.default.removeItem(at: folder)
                    return
                }
                self.reading = false
                var ownsFolder = true
                defer { if ownsFolder { try? FileManager.default.removeItem(at: folder) } }
                guard case let .success((duration, silence)) = sample else { return }
                if silence >= self.setting("command_silence_timeout_seconds", 2.5, 0.2...60)
                    || duration >= self.setting("command_listen_timeout_seconds", 15, 1...300) {
                    self.finish(id)
                    return
                }
                guard self.probe == nil, duration >= self.setting("command_min_audio_seconds", 0.7, 0.1...10) else { return }
                self.probe = try? Whisper.run(cli: self.cli, model: self.model, wav: wav,
                                              language: self.defaults.string(forKey: "language") ?? "auto",
                                              beamSize: 1, threads: self.defaults.object(forKey: "threads") as? Int ?? 4) { [weak self] result in
                    defer { try? FileManager.default.removeItem(at: folder) }
                    guard let self, self.generation == id else { return }
                    self.probe = nil
                    guard case let .success(text) = result, let capture = self.modes.matchedCapture(text) else { return }
                    if capture.isEmpty || silence >= self.setting("command_capture_silence_seconds", 0.9, 0.1...10) {
                        self.finish(id)
                    }
                }
                ownsFolder = self.probe == nil
            }
        }
    }

    // AudioCapture snapshots are canonical 44-byte-header, 16 kHz mono PCM16 WAVs.
    static func trailingSilence(_ wav: URL, threshold: Double) throws -> Double {
        let data = try Data(contentsOf: wav, options: .mappedIfSafe)
        guard data.count >= 44 else { throw Failure("Incomplete command audio snapshot") }
        let window = 800
        var end = data.count
        let limit = threshold * threshold * 32768 * 32768 * Double(window)
        while end - 44 >= window * 2 {
            var energy = 0.0
            for index in stride(from: end - window * 2, to: end, by: 2) {
                let sample = Double(Int16(bitPattern: UInt16(data[index]) | UInt16(data[index + 1]) << 8))
                energy += sample * sample
            }
            if energy >= limit { break }
            end -= window * 2
        }
        return Double(data.count - end) / 32000
    }
}
