import Foundation
import AVFoundation

func check(_ value: Bool, _ message: String) {
    if !value { fatalError(message) }
}

func awaitCallback(_ done: () -> Bool) {
    let deadline = Date().addingTimeInterval(5)
    while !done(), Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    check(done(), "CLI completion timed out")
}

func testRuntimePaths(in directory: URL) throws {
    let suite = "LocalSTT.RuntimeTests." + UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    let fm = FileManager.default
    let installed = directory.appendingPathComponent("LocalSTT.app")
    let runtime = RuntimePaths(bundle: installed)
    for file in RuntimeFile.allCases {
        let url = installed.appendingPathComponent(file.bundlePath)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        if file == .cli { try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path) }
        check(runtime.path(file, in: prefs) == url.path, "Fresh profile: " + file.rawValue)
        check(prefs.object(forKey: file.rawValue) == nil, "Bundled default persisted")
    }
    let prototype = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/LocalSTT Prototype/Runtime")
    prefs.set(prototype.appendingPathComponent(RuntimeFile.cli.filename).path, forKey: "cli")
    prefs.set("/Old Checkout/macos/engine/.work/models/" + RuntimeFile.model.filename, forKey: "model")
    let customVAD = directory.appendingPathComponent(RuntimeFile.vad.filename).path
    prefs.set(customVAD, forKey: "native_vad_path")
    runtime.migratePrototype(in: prefs)
    check(prefs.object(forKey: "cli") == nil && prefs.object(forKey: "model") == nil, "Prototype defaults pinned")
    check(runtime.path(.vad, in: prefs) == customVAD, "Custom VAD overwritten")
    let moved = directory.appendingPathComponent("Renamed LocalSTT.app")
    try fm.moveItem(at: installed, to: moved)
    let relocated = RuntimePaths(bundle: moved)
    check(relocated.path(.cli, in: prefs) == moved.appendingPathComponent("Contents/Helpers/whisper-cli").path, "Moved CLI")
    check(relocated.path(.model, in: prefs) == moved.appendingPathComponent("Contents/Resources/Models/ggml-large-v3-turbo-q5_0.bin").path, "Moved weights")
    prefs.set(prototype.appendingPathComponent(RuntimeFile.cli.filename).path, forKey: "cli")
    relocated.migratePrototype(in: prefs)
    check(relocated.path(.cli, in: prefs).hasPrefix(prototype.path + "/"), "Repeated migration overrode a subsequent choice")

    prefs.removePersistentDomain(forName: suite)
    let customCLI = "/opt/homebrew/bin/whisper-cli"
    let customModel = directory.appendingPathComponent(RuntimeFile.model.filename).path
    prefs.set(customCLI, forKey: "cli")
    prefs.set(customModel, forKey: "model")
    prefs.set(installed.appendingPathComponent(RuntimeFile.vad.bundlePath).path, forKey: "native_vad_path")
    relocated.migratePrototype(in: prefs)
    check(relocated.path(.cli, in: prefs) == customCLI && relocated.path(.model, in: prefs) == customModel,
          "Upgrade replaced explicit paths")
    check(relocated.path(.vad, in: prefs) == moved.appendingPathComponent("Contents/Resources/Models/ggml-silero-v5.1.2.bin").path, "Moved VAD")
    print("PASS: clean bundle, prototype migration, moved app and custom runtime paths")
}

func testKeys() {
    let suite = "LocalSTT.Tests." + UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    check(DeliveryTiming(prefs).interval == 0.001, "Windows typing interval default")
    prefs.set(50, forKey: "typingSpeed")
    check(DeliveryTiming(prefs).interval == 0.02, "Existing speed must retain timing")
    prefs.set(0.0, forKey: "typewrite_interval_seconds")
    check(DeliveryTiming(prefs).interval == 0, "Zero means no inter-character delay")
    let vocabulary = Vocabulary(terms: [], replacements: ["post gres": "PostgreSQL", "post": "POST"])
    check(vocabulary.correct("post gres Post postscript") == "PostgreSQL POST postscript", "Dictionary replacement boundaries")
    check(HotKey.savedBinding(in: prefs) == .safeDefault, "Fresh installation must not monitor F5")
    prefs.set(96, forKey: "hotKeyCode")
    check(HotKey.savedBinding(in: prefs) == .safeDefault, "Incomplete preferences activated F5")
    prefs.set(0, forKey: "hotKeyModifiers")
    check(HotKey.savedBinding(in: prefs) == .microphoneF5, "Explicit F5 preference lost")
    prefs.set(700, forKey: "hotKeyCode")
    check(HotKey.savedBinding(in: prefs) == .safeDefault, "Invalid key binding accepted")

    check(MicKey.decode(page: 0x07, usage: 0x3e) == .f5, "SDK F5 mapping")
    check(MicKey.decode(page: 0x0c, usage: 0xcf) == .voice, "SDK Voice Command mapping")
    check(MicKey.decode(page: 0x07, usage: 0xcf) == nil, "Wrong usage page")
    check(MicKey.decode(page: 0x0c, usage: 0xe2) == nil, "Mute is unrelated")
    for key in [MicKey.f5, .voice] {
        var g = KeyGesture()
        check(g.receive(key, down: true, time: 0, phase: .idle) == .start, "Tap starts capture")
        check(g.receive(key, down: true, time: 0.1, phase: .recording) == nil, "Repeat")
        check(g.receive(key, down: false, time: 0.449, phase: .recording) == nil, "Tap stays latched")
        check(g.receive(key, down: true, time: 1, phase: .recording) == .end, "Second tap stops")
        check(g.receive(key, down: false, time: 2, phase: .idle) == nil, "Release after stop")
        check(g.receive(key, down: true, time: 0, phase: .idle) == .start, "Hold starts immediately")
        let other: MicKey = key == .voice ? .f5 : .voice
        check(g.receive(other, down: false, time: 0.5, phase: .recording) == nil, "Unrelated release")
        check(g.receive(key, down: false, time: 0.5, phase: .recording) == .end, "Hold release stops")
        check(g.receive(key, down: true, time: 0, phase: .recognizing) == nil, "Busy down")
        check(g.receive(key, down: false, time: 1, phase: .idle) == nil, "Busy release")
        _ = g.receive(key, down: true, time: 0, phase: .idle)
        check(g.receive(key, down: false, time: 0.45, phase: .preparing) == .end, "Hold ended before permission")
    }
    print("PASS: HID decoding, tap/hold, repeat, busy and delayed permission for both keys.")
}

func runTests() throws {
    let session = Session()
    let pending = session.begin()!
    session.cancel()
    check(!session.accepts(pending), "Late permission grant accepted")
    let capture = session.begin()!
    var stops = 0
    session.recording(capture) { stops += 1 }
    session.cancel()
    session.cancel()
    check(stops == 1 && session.phase == .idle, "Capture cancellation failed")

    let output = session.begin()!
    session.recording(output) {}
    session.recognizing(output) {}
    session.delivering(output) { stops += 1 }
    check(session.begin() == nil, "Delivery allowed overlapping input")
    session.cancel()
    session.finish(output) { fatalError("Cancelled delivery completed") }
    check(stops == 2, "Delivery was not cancelled")

    let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let cli = root.appendingPathComponent("mock whisper-cli")
    let model = root.appendingPathComponent("mock model.bin")
    let wav = root.appendingPathComponent("sample.wav")
    let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    do {
        let file = try AVAudioFile(forWriting: wav, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let samples = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000)!
        samples.frameLength = 16000
        samples.int16ChannelData![0].initialize(repeating: 0, count: 16000)
        try file.write(from: samples)
    }
    try Data().write(to: model)
    let script = """
    #!/bin/sh
    set -eu
    test "$1" = -m && test -f "$2" && test "$3" = -f && test -s "$4" || exit 4
    test "$5" = -l && test "$6" = ru && test "$7" = -otxt && test "$8" = -of || exit 5
    test "$(head -c4 "$4")" = RIFF || exit 6
    test "${10}" = -bs && test "${11}" = 3 && test "${12}" = -t && test "${13}" = 2 || exit 7
    printf ' hello мир ' > "$9.txt"
    """
    try script.write(to: cli, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
    let id = session.begin()!
    session.recording(id) {}
    var delivered: [String] = []
    var callbacks = 0
    let child = try Whisper.run(cli: cli.path, model: model.path, wav: wav, language: "ru", beamSize: 3, threads: 2) { result in
        check((try? result.get()) == "hello мир", "Mock CLI contract failed")
        callbacks += 1
        session.finish(id) { delivered.append("stale") }
    }
    session.recognizing(id) { if child.isRunning { child.terminate() } }
    check(session.begin() == nil, "Busy session accepted another start")
    // Block the main queue until the child exits. Its successful result is now late.
    while child.isRunning { Thread.sleep(forTimeInterval: 0.005) }
    session.cancel()
    let next = session.begin()!
    session.recording(next) {}
    session.recognizing(next) {}
    awaitCallback { callbacks == 1 }
    check(delivered.isEmpty && session.accepts(next), "Cancelled result escaped into next session")
    session.finish(next) { delivered.append("current") }
    session.finish(next) { delivered.append("duplicate") }
    check(delivered == ["current"], "Expected exactly one delivery")

    try "#!/bin/sh\nexec /bin/sleep 30\n".write(to: cli, atomically: false, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
    let slow = session.begin()!
    session.recording(slow) {}
    let sleeper = try Whisper.run(cli: cli.path, model: model.path, wav: wav) { result in
        if case .success = result { fatalError("Cancelled process reported success") }
        callbacks += 1
        session.finish(slow) { fatalError("Cancelled process delivered") }
    }
    session.recognizing(slow) { sleeper.terminate() }
    session.cancel()
    awaitCallback { callbacks == 2 }
    check(!sleeper.isRunning, "CLI still running after cancellation")
}

// Optional integration with a real installation. Keep transcript files in the test fixture.
func runExternalCLI(cli: String, model: String, source: String) throws {
    let dir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let job = dir.appendingPathComponent("real CLI")
    try FileManager.default.createDirectory(at: job, withIntermediateDirectories: false)
    let wav = job.appendingPathComponent("real speech.wav")
    try FileManager.default.copyItem(at: URL(fileURLWithPath: source), to: wav)
    var output: Result<String, Error>?
    let process = try Whisper.run(cli: cli, model: model, wav: wav) { output = $0 }
    while output == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    withExtendedLifetime(process) {}
    print("whisper-cli transcript:", try output!.get())
}

try testRuntimePaths(in: URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
testKeys()
try runTests()
if CommandLine.arguments.count == 5 {
    try runExternalCLI(cli: CommandLine.arguments[2], model: CommandLine.arguments[3], source: CommandLine.arguments[4])
}
print("PASS: permission, capture, active CLI and late successful completion cancellation; single delivery.")
