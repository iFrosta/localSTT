import AppKit
import AVFoundation
import IOKit.hid
import ApplicationServices

private struct DictationPreferences {
    let cli, model, language, microphone, mode: String
    let beam, threads: Int
    let timing: DeliveryTiming
    let clipboard: Bool
    let evaluationLimit: Int?
    let liveModel: String

    init(_ defaults: UserDefaults) {
        let paths = RuntimePaths()
        cli = paths.path(.cli, in: defaults)
        model = paths.path(.model, in: defaults)
        language = defaults.string(forKey: "language") ?? "auto"
        microphone = defaults.string(forKey: "microphoneUID") ?? ""
        mode = defaults.string(forKey: "deliveryMode") ?? "typewrite"
        beam = max(1, defaults.object(forKey: "beamSize") as? Int ?? 5)
        threads = max(1, defaults.object(forKey: "threads") as? Int ?? 4)
        timing = DeliveryTiming(defaults)
        let alternate = defaults.string(forKey: "live_model") ?? ""
        liveModel = alternate.isEmpty ? model : alternate
        evaluationLimit = defaults.bool(forKey: "eval_recording")
            ? min(1000, max(1, defaults.object(forKey: "eval_keep") as? Int ?? 50)) : nil
        clipboard = defaults.bool(forKey: "copyToClipboard")
    }
}

@MainActor
final class App: NSObject, NSApplicationDelegate {
    private let session = Session()
    private var item: NSStatusItem!
    private lazy var statusIcon: NSImage? = {
        let image = Bundle.main.image(forResource: "LocalSTTMenuTemplate")
        image?.isTemplate = true
        return image
    }()
    private let menu = NSMenu()
    private let status = NSMenuItem()
    private let toggleItem = NSMenuItem()
    private let cancelItem = NSMenuItem()
    private let cleanupItem = NSMenuItem()
    private let commandItem = NSMenuItem()
    private let inputAccessItem = NSMenuItem()
    private var warnedAboutAccess = false
    private let settingsItem = NSMenuItem()
    private lazy var settings = SettingsWindowController(shortcutEvents: keys, applyShortcuts: { [weak self] draft in
        guard let self, self.session.phase == .idle else { throw Failure("Stop recording before changing shortcuts.") }
        if draft.needsInputMonitoring && IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted
            && !IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) {
            throw Failure("Allow LocalSTT in Input Monitoring, then save the shortcut again.")
        }
        try self.keys.apply(draft, confirmF5: true)
    })
    private lazy var keys = ModeShortcuts(phase: { [weak self] in self?.session.phase ?? .idle },
                                          receive: { [weak self] action in self?.keyAction(action) })
    private let api = LocalAPI()
    private let modes = DictationModes()
    private let releases = ReleaseCheck()
    private var mode: ShortcutMode = .dictation
    private var autoStop: CommandAutoStop?
    private var live: LiveCapture?
    private var liveMonitor: Timer?
    private var updateTimer: Timer?
    private var menuTitles: [(NSMenuItem, String)] = []
    private let releaseItem = NSMenuItem()
    private var recorder: AudioCapture?
    private var recordingURL: URL?
    private var preferences: DictationPreferences?
    private var recordingID: UUID?
    private var target: Target?
    private var note = "Ready"
    private let defaults = UserDefaults.standard
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let identifier = Bundle.main.bundleIdentifier,
           let other = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first(where: {
               $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated
           }) {
            other.activate(options: [])
            NSApp.terminate(nil)
            return
        }
        RuntimePaths().migratePrototype(in: defaults)
        do {
            try modes.prepareEditableCommands()
            for filename in ["cleanup-prompt.txt", "dictionary.json"] {
                let destination = modes.directory.appendingPathComponent(filename)
                if !FileManager.default.fileExists(atPath: destination.path),
                   let source = Bundle.main.resourceURL?.appendingPathComponent(filename) {
                    try FileManager.default.copyItem(at: source, to: destination)
                }
            }
        } catch { note = "Local files: " + error.localizedDescription }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.menu = menu
        menu.autoenablesItems = false
        menu.addItem(status)
        status.isEnabled = false
        add(toggleItem, "Start recording", #selector(toggle))
        add(cleanupItem, "Dictate with AI cleanup", #selector(cleanupRecording))
        add(commandItem, "Voice command", #selector(commandRecording))
        add(cancelItem, "Cancel dictation", #selector(cancel))
        menu.addItem(.separator())
        add(inputAccessItem, "Enable automatic text input…", #selector(openInputAccess))
        add(settingsItem, "Settings…", #selector(openSettings))
        settingsItem.keyEquivalent = ","
        menu.addItem(.separator())
        add(NSMenuItem(), "Quit LocalSTT", #selector(quit))
        add(releaseItem, "Open latest release", #selector(openRelease))
        do { try keys.start() }
        catch { note = "Shortcut unavailable: " + error.localizedDescription }
        do { try api.start() } catch { note += " • API: " + error.localizedDescription }
        NotificationCenter.default.addObserver(self, selector: #selector(manualReleaseCheck), name: Notification.Name("LocalSTT.CheckRelease"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: Notification.Name("LocalSTT.InterfaceLanguageChanged"), object: nil)
        checkRelease()
        maintainHistory()
        NotificationCenter.default.addObserver(self, selector: #selector(maintainHistory),
                                               name: Notification.Name("LocalSTT.RetentionChanged"), object: nil)
        updateTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkRelease(); self?.maintainHistory() }
        }
        refresh()
    }

    @objc private func maintainHistory() {
        guard defaults.bool(forKey: "historyEnabled") else { return }
        do {
            try TranscriptHistory(url: modes.directory.appendingPathComponent("history.jsonl"))
                .prune(keeping: defaults.string(forKey: "history_keep"))
        } catch { note = "History: " + error.localizedDescription }
        DictionaryPane.updateIfNeeded(directory: modes.directory, defaults: defaults)
    }

    @objc private func openInputAccess() {
        SettingsWindowController.openInputAccess()
    }

    private func warnIfDenied(_ status: String) {
        guard status == Target.denied, !warnedAboutAccess else { return }
        warnedAboutAccess = true
        let russian = defaults.string(forKey: "interfaceLanguage") == "ru"
        let alert = NSAlert()
        alert.messageText = russian ? "Диктовка скопирована в буфер" : "Dictation copied to the clipboard"
        alert.informativeText = (russian
            ? "Для автоматической вставки включите LocalSTT в разделе «Универсальный доступ». Если переключатель уже включён, удалите только запись LocalSTT и добавьте эту копию заново."
            : "Enable LocalSTT in Accessibility to insert text automatically. If it is already on, remove only the LocalSTT entry and add this copy again.") + "\n\n" + Bundle.main.bundlePath
        alert.addButton(withTitle: russian ? "Открыть настройки" : "Open Settings")
        alert.addButton(withTitle: russian ? "Позже" : "Later")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { openInputAccess() }
    }

    private func add(_ entry: NSMenuItem, _ title: String, _ action: Selector) {
        menuTitles.append((entry, title))
        entry.title = MenuLanguage.text(title, in: defaults)
        entry.target = self
        entry.action = action
        menu.addItem(entry)
    }

    @objc private func refresh() {
        let phase = session.phase
        if let message = keys.phaseChanged() { note = message }
        for (entry, title) in menuTitles { entry.title = MenuLanguage.text(title, in: defaults) }
        let localizedNote = MenuLanguage.text(note, in: defaults)
        status.title = localizedNote
        releaseItem.isHidden = defaults.string(forKey: "newRelease") == nil
        item.button?.image = statusIcon
        item.button?.imagePosition = .imageLeading
        item.button?.title = phase == .recording ? "●" : phase == .recognizing || phase == .delivering ? "…" : ""
        item.button?.setAccessibilityLabel("LocalSTT, " + localizedNote)
        item.button?.toolTip = localizedNote
        toggleItem.title = MenuLanguage.text(phase == .recording ? "Stop and transcribe" : "Start recording", in: defaults)
        toggleItem.isEnabled = phase == .idle || phase == .recording
        cleanupItem.isEnabled = phase == .idle
        commandItem.isEnabled = phase == .idle && (defaults.object(forKey: "commandsEnabled") as? Bool ?? true)
        cancelItem.isEnabled = phase != .idle
        settingsItem.isEnabled = phase == .idle
        inputAccessItem.isHidden = AXIsProcessTrusted()
        if inputAccessItem.isHidden { warnedAboutAccess = false }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return true
    }

    @objc private func openSettings() {
        guard session.phase == .idle else { return }
        settings.show()
    }

    @objc private func openRelease() {
        NSWorkspace.shared.open(ReleaseCheck.downloadPage)
    }
    @objc private func manualReleaseCheck() {
        Task { await releases.checkIfDue(force: true); refresh() }
    }

    private func checkRelease() {
        Task { await releases.checkIfDue(); refresh() }
    }

    private func keyAction(_ action: ModeShortcuts.Action) {
        switch action {
        case .start(let selected): begin(selected)
        case .selectMode(let selected):
            mode = selected
            resetMonitoring()
            if session.phase == .recording { configureMonitoring() }
        case .end: if session.phase == .preparing { cancel() } else { stop() }
        case .cancel: cancel()
        }
    }

    @objc private func toggle() {
        if session.phase == .recording { stop() } else { begin(.dictation) }
    }
    @objc private func cleanupRecording() { begin(.cleanup) }
    @objc private func commandRecording() { begin(.command) }

    private func begin(_ selected: ShortcutMode) {
        guard NSApp.modalWindow == nil else { return }
        if selected == .command && !(defaults.object(forKey: "commandsEnabled") as? Bool ?? true) {
            note = "Voice commands are disabled in Settings."
            refresh()
            return
        }
        guard let id = session.begin() else { return }
        mode = selected
        let prefs = DictationPreferences(defaults)
        preferences = prefs
        do { try Whisper.validate(cli: prefs.cli, model: prefs.model) }
        catch { fail(error); return }
        target = Target()
        note = "Waiting for microphone access…"
        refresh()
        AVCaptureDevice.requestAccess(for: .audio) { allowed in
            DispatchQueue.main.async {
                guard self.session.accepts(id) else { return }
                guard allowed else { self.fail(Failure("Allow microphone access in System Settings.")); return }
                do { try self.start(id) } catch { self.fail(error) }
            }
        }
    }

    private func start(_ id: UUID) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LocalSTT-" + id.uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            let url = directory.appendingPathComponent("audio.wav")
            let audio = try AudioCapture(url: url, microphoneUID: preferences?.microphone ?? "") { [weak self] error in
                DispatchQueue.main.async {
                    guard let self, self.session.accepts(id) else { return }
                    self.fail(error)
                }
            }
            try audio.start()
            recorder = audio
            recordingURL = url
            recordingID = id
            session.recording(id) {
                audio.cancel()
                try? FileManager.default.removeItem(at: directory)
            }
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        configureMonitoring()
        note = "Recording…"
        refresh()
    }

    private func configureMonitoring() {
        guard let recorder, let prefs = preferences, let destination = target else { return }
        if mode == .command {
            let watcher = CommandAutoStop(capture: recorder, modes: modes, cli: prefs.cli, model: prefs.model,
                                          defaults: defaults, onStop: { [weak self] in self?.stop() })
            autoStop = watcher
            watcher.start()
        } else if mode == .dictation && defaults.bool(forKey: "live_dictation") {
            startLive(recorder, destination, prefs)
        }
    }

    private func resetMonitoring() {
        autoStop?.cancel()
        autoStop = nil
        liveMonitor?.invalidate()
        liveMonitor = nil
        live?.cancel()
        live = nil
    }

    private func startLive(_ audio: AudioCapture, _ destination: Target, _ prefs: DictationPreferences) {
        let prompt = (try? Vocabulary.load()?.initialPrompt(language: prefs.language)) ?? ""
        let worker = LiveCapture(capture: audio, cli: prefs.cli, model: prefs.liveModel, language: prefs.language,
                                 beamSize: prefs.beam, threads: prefs.threads, interval: 1, prompt: prompt, canDeliver: { destination.focused },
                                 onConfirmed: { destination.appendLive($0) })
        live = worker
        var started = false
        liveMonitor = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self, weak worker] _ in
            MainActor.assumeIsolated {
                guard let self, let worker, self.live === worker else { return }
                if !destination.focused { worker.focusLost(); return }
                let modifiers: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
                if !started && NSEvent.modifierFlags.intersection(modifiers).isEmpty {
                    started = true
                    worker.start()
                }
            }
        }
    }

    private func stop() {
        guard let audio = recorder, let id = recordingID, let destination = target, let url = recordingURL, let prefs = preferences else { return }
        let directory = url.deletingLastPathComponent()
        recorder = nil
        recordingID = nil
        target = nil
        let finishedLive = live
        let finishedMode = mode
        autoStop?.cancel()
        autoStop = nil
        liveMonitor?.invalidate()
        liveMonitor = nil
        live?.stop()
        live = nil
        let normalizePeak = defaults.object(forKey: "input_normalize_peak") as? Double ?? 0.35
        let maxGain = defaults.object(forKey: "input_max_gain") as? Double ?? 25
        session.finalizeRecording(id, directory: directory, work: { cancellation in
            try audio.stop(normalizePeak: normalizePeak, maxGain: maxGain, checkCancellation: cancellation.check)
            try cancellation.check()
            let file = try AVAudioFile(forReading: url)
            let format = file.fileFormat
            guard file.length > 0, format.sampleRate == 16000, format.channelCount == 1,
                  format.commonFormat == .pcmFormatInt16 else { throw Failure("Empty or invalid 16 kHz mono PCM recording.") }
            return Double(file.length) / format.sampleRate
        }, onFailure: { self.fail($0) }, launch: { duration in
            let began = ProcessInfo.processInfo.systemUptime
            let process = try Whisper.runJob(cli: prefs.cli, model: prefs.model, wav: url, language: prefs.language,
                                          beamSize: prefs.beam, threads: prefs.threads) { result in
                guard self.session.accepts(id) else { self.session.discardRecording(directory); return }
                let elapsed = ProcessInfo.processInfo.systemUptime - began
                if self.defaults.object(forKey: "performanceTracking") as? Bool ?? true {
                    self.defaults.set(duration, forKey: "lastAudioSeconds")
                    self.defaults.set(elapsed, forKey: "lastRecognitionSeconds")
                }
                switch result {
                case .success(let text):
                    self.api.record(audioSeconds: duration, processingSeconds: elapsed)
                    self.note = "Delivering…"
                    let task = Task { @MainActor in
                        defer { self.session.discardRecording(directory) }
                        do {
                            let (finalText, status) = try await self.route(text, mode: finishedMode, live: finishedLive,
                                                                         target: destination, prefs: prefs)
                            try Task.checkCancellation()
                            self.session.finish(id) {
                                self.note = status
                                do { if let finalText { try self.saveLast(finalText) } } catch { self.note += " Could not save last transcript." }
                                if finishedMode != .command, let limit = prefs.evaluationLimit, duration >= 0.5 {
                                    do {
                                        try EvaluationStore(directory: self.modes.directory).save(wav: url, info: [
                                            "text": text, "language": prefs.language, "beam_size": prefs.beam,
                                            "model": URL(fileURLWithPath: prefs.model).lastPathComponent,
                                            "live": finishedLive != nil, "processing_seconds": elapsed
                                        ], keep: limit)
                                    } catch { self.note += " Evaluation: " + error.localizedDescription }
                                }
                                self.refresh()
                                self.warnIfDenied(status)
                            }
                        } catch { if self.session.accepts(id) { self.fail(error) } }
                    }
                    self.session.delivering(id) { task.cancel() }
                case .failure(let error):
                    self.session.discardRecording(directory)
                    self.fail(error)
                }
                self.refresh()
            }
            self.note = "Recognizing…"
            self.refresh()
            return { process.cancel() }
        })
        note = "Finalizing recording…"
        refresh()
    }

    private func route(_ text: String, mode: ShortcutMode, live: LiveCapture?, target: Target,
                       prefs: DictationPreferences) async throws -> (String?, String) {
        try Task.checkCancellation()
        var full = text
        if mode == .command {
            var repeated: String?
            let handlers = DictationModeHandlers(repeatLast: {
                let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                repeated = try String(contentsOf: base.appendingPathComponent("LocalSTT/last-transcript.txt"), encoding: .utf8)
            }, language: { self.defaults.set($0, forKey: "language") },
               delivery: { self.defaults.set($0, forKey: "deliveryMode") })
            let name = try modes.execute(text, handlers: handlers, cancelled: { Task.isCancelled })
            if let repeated {
                _ = try await target.deliver(repeated, mode: prefs.mode, timing: prefs.timing, keepClipboard: prefs.clipboard)
            }
            return (nil, "Command: " + name)
        }
        if mode == .cleanup {
            let began = ProcessInfo.processInfo.systemUptime
            full = await modes.cleanup(text)
            try Task.checkCancellation()
            if defaults.object(forKey: "performanceTracking") as? Bool ?? true {
                defaults.set(ProcessInfo.processInfo.systemUptime - began, forKey: "lastCleanupSeconds")
            }
        }
        var tail = full
        if let live {
            switch live.finish(full) {
            case .none:
                if prefs.clipboard { _ = target.copy(full) }
                return (full, "Live dictation complete.")
            case .clipboard(let all): return (full, target.copy(all))
            case .insert(let remaining): tail = remaining
            }
        }
        let status = try await target.deliver(tail, mode: prefs.mode, timing: prefs.timing, keepClipboard: prefs.clipboard)
        if live != nil && (prefs.clipboard || status.contains("clipboard") || status.contains("copied")) { _ = target.copy(full) }
        return (full, status)
    }

    private func saveLast(_ text: String) throws {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true).appendingPathComponent("LocalSTT")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try text.write(to: support.appendingPathComponent("last-transcript.txt"), atomically: true, encoding: .utf8)
        if defaults.bool(forKey: "historyEnabled") {
            let path = support.appendingPathComponent("history.jsonl")
            if !FileManager.default.fileExists(atPath: path.path) {
                try Data().write(to: path, options: .withoutOverwriting)
            }
            var row = try JSONSerialization.data(withJSONObject: ["ts": ISO8601DateFormatter().string(from: Date()), "text": text])
            row.append(0x0a)
            let file = try FileHandle(forWritingTo: path)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: row)
        }
    }

    private func fail(_ error: Error) {
        cancel()
        note = error.localizedDescription
        refresh()
    }

    @objc private func cancel() {
        resetMonitoring()
        session.cancel()
        recorder = nil
        recordingID = nil
        target = nil
        note = "Cancelled"
        refresh()
    }

    @objc private func quit() { NSApp.terminate(nil) }
    func applicationWillTerminate(_ notification: Notification) { resetMonitoring(); session.shutdown(); api.stop(); updateTimer?.invalidate() }
}

let delegate = MainActor.assumeIsolated { App() }
let application = NSApplication.shared
application.setActivationPolicy(.accessory)
application.delegate = delegate
application.run()
