import Foundation

private func check(_ condition: Bool, _ why: String) throws {
    guard condition else { throw Failure(why) }
}

private final class StubOllama: URLProtocol {
    static var chatModel = ""
    static var content = "  Corrected text.  "
    static var status = 200
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let reply: [String: Any]
        switch url.path {
        case "/api/tags":
            reply = ["models": [["name": "qwen:test", "size": 20], ["name": "qwen3:4b", "size": 200],
                                ["name": "qwen3:4b-instruct", "size": 1e15], ["name": "remote", "remote_host": "example"]]]
        case "/api/chat":
            var data = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 1024)
                while true {
                    let n = stream.read(&buffer, maxLength: buffer.count)
                    if n <= 0 { break }
                    data.append(buffer, count: n)
                }
            }
            let body = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
            Self.chatModel = body["model"] as! String
            precondition((body["messages"] as? [[String: String]]) == [
                ["role":"system", "content":"One\nTwo"], ["role":"user", "content":"original"]
            ])
            precondition(body["stream"] as? Bool == false && body["think"] as? Bool == false)
            reply = ["message": ["content": Self.content]]
        case "/api/pull": reply = ["status": "success"]
        default: fatalError("Unexpected Ollama path")
        }
        client!.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: Self.status, httpVersion: nil,
                                                              headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client!.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: reply))
        client!.urlProtocolDidFinishLoading(self)
    }
}

@main
struct ModesTests {
    @MainActor static func main() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        let suite = "LocalSTT-tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try shortcutTests(defaults)
        if CommandLine.arguments.dropFirst(2).first == "--shortcuts-only" { return }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubOllama.self]
        let modes = DictationModes(defaults: defaults, directory: directory, network: URLSession(configuration: config))
        try commands(modes)
        try await cleanup(modes)
        try await autoStop(modes)
        if CommandLine.arguments.count == 6 {
            let args = CommandLine.arguments
            defaults.set(args[5], forKey: "ollamaBaseURL")
            let local = DictationModes(defaults: defaults, directory: directory)
            print("Local Ollama listed", try await local.installedModels().count, "model(s)")
            try await realCommandProbe(local, wav: URL(fileURLWithPath: args[2]), cli: args[3], model: args[4])
        }
        print("Modes passed: upstream patterns, dispatch, editable commands, queue, Ollama and auto-stop")
    }

    static func commands(_ modes: DictationModes) throws {
        let fixtures: [(String, String, String?)] = [
            ("ВЫКЛЮЧИ подсветку.", "выключи подсветку", ""),
            ("выключи подсветку пожалуйста", "выключи подсветку", ""),
            ("я сказал выключи подсветку", "выключи подсветку", nil),
            ("выключи подсветкуновую", "выключи подсветку", nil),
            ("вставь ещё раз", "вставь еще раз", ""),
            ("создай задачу Купить молоко!", "создай задачу *", "купить молоко"),
            ("создай задачу", "создай задачу *", nil),
            ("создай задачумолоко", "создай задачу *", nil),
            ("поставь таймер на пять минут.", "поставь таймер на * минут", "пять"),
            ("поставь таймер на пять минут завтра", "поставь таймер на * минут", nil),
            ("сейчас black out пожалуйста", "*blackout", ""),
            ("сейчас blackouts", "*blackout", nil), ("something", "*", nil),
            ("создай задачу тест", "создай * *", nil), ("anything", "", nil)
        ]
        for (text, pattern, result) in fixtures {
            try check(DictationModes.matchPattern(text, pattern) == result, "pattern: " + pattern)
        }
        try modes.prepareEditableCommands()
        var calls: [String] = []
        let handlers = DictationModeHandlers(repeatLast: { calls.append("repeat") }, language: { calls.append($0) },
                                            delivery: { calls.append($0) }, process: { calls.append(([$0] + $1).joined(separator: "|")) },
                                            launch: { calls.append($0) }, todo: { calls.append($1 + ":" + $0) })
        for text in ["вставь ещё раз", "switch to russian", "switch to typing", "open a terminal", "open Safari.", "add a task test!"] {
            try modes.execute(text, handlers: handlers)
        }
        try check(calls == ["repeat","ru","typewrite","/usr/bin/open|-a|Terminal","safari","Tasks:test"], "handler order and arguments")
        var real = handlers
        real.todo = nil
        try modes.execute("создай задачу Купить молоко.", handlers: real)
        let queue = try Data(contentsOf: modes.directory.appendingPathComponent("todo-queue.jsonl"))
        let entry = try JSONSerialization.jsonObject(with: queue) as! [String: String]
        try check(entry["title"] == "купить молоко" && entry["status"] == "queued_locally" && entry["list"] == "Tasks", "todo queue")
        var checks = 0
        let cancelled = try? modes.execute("paste that again", handlers: handlers, cancelled: { checks += 1; return checks == 2 })
        try check(cancelled == nil && calls.count == 6, "late cancellation")
        modes.defaults.set(false, forKey: "commandsEnabled")
        try check(modes.matchedCapture("paste that again") == nil, "global disable")
        modes.defaults.removeObject(forKey: "commandsEnabled")

        let url = modes.directory.appendingPathComponent("commands.json")
        let bytes = try Data(contentsOf: url)
        defer { try? bytes.write(to: url) }
        let edited = Data(#"{"commands":[{"name":"disabled","enabled":false,"type":"localstt","action":"repeat","patterns":["test"]},{"name":"missing","requires":["exe:/missing"],"type":"localstt","action":"repeat","patterns":["test"]},{"name":"chosen","type":"process","command":"/usr/bin/true","args":[],"patterns":["test *"]}]}"#.utf8)
        try edited.write(to: url)
        try modes.prepareEditableCommands()
        try check(try Data(contentsOf: url) == edited, "preserve user edits")
        let native = DictationModeHandlers(repeatLast: {}, language: { _ in }, delivery: { _ in })
        try check(try modes.execute("test untrusted speech", handlers: native) == "chosen", "real process with configured arguments")
        try Data("[]".utf8).write(to: url)
        try check(modes.matchedCapture("paste that again") == nil, "malformed config fails closed")
    }

    static func cleanup(_ modes: DictationModes) async throws {
        let defaults = modes.defaults
        try "\u{feff} One\r\nTwo ".write(to: modes.directory.appendingPathComponent("cleanup-prompt.txt"), atomically: true, encoding: .utf8)
        try check(try await modes.installedModels().count == 3, "local model list")
        try check(await modes.cleanup("original") == "Corrected text." && StubOllama.chatModel == "qwen3:4b", "default priority and memory budget")
        defaults.set("missing, QWEN:test ", forKey: "preferred_ollama_cleanup_models")
        try check(await modes.cleanup("original") == "Corrected text." && StubOllama.chatModel == "qwen:test", "preferred order")
        defaults.set(["QWEN:test"], forKey: "preferred_ollama_cleanup_models")
        try check(await modes.cleanup("original") == "Corrected text." && StubOllama.chatModel == "qwen:test", "Settings array preference")
        defaults.set(["missing"], forKey: "preferred_ollama_cleanup_models")
        try check(await modes.cleanup("original") == "Corrected text." && StubOllama.chatModel == "qwen3:4b", "upstream fallback")
        StubOllama.status = 500
        do {
            try await modes.pullModel("local")
            throw Failure("pull should fail")
        } catch { try check(defaults.string(forKey: "ollamaModel") == nil, "failed pull changed selection") }
        try check(await modes.cleanup("original") == "original" && defaults.string(forKey: "lastCleanupError") != nil, "HTTP fallback")
        StubOllama.status = 200
        try await modes.pullModel("local")
        StubOllama.content = " "
        try check(await modes.cleanup("original") == "original" && StubOllama.chatModel == "local", "empty content and explicit selection")
        StubOllama.content = "OK"
        try check(await modes.cleanup("original") == "OK" && defaults.object(forKey: "lastCleanupError") == nil, "clear diagnostics")
    }

    // Optional fixture should contain a fixed built-in command, e.g. "repeat the last text".
    @MainActor static func realCommandProbe(_ modes: DictationModes, wav: URL, cli: String, model: String) async throws {
        let defaults = modes.defaults
        defaults.set(true, forKey: "command_auto_stop")
        defaults.set("en", forKey: "language")
        defaults.set(30, forKey: "command_listen_timeout_seconds")
        defaults.set(30, forKey: "command_silence_timeout_seconds")
        let bytes = try Data(contentsOf: wav)
        let duration = Double(bytes.count - 44) / 32000
        var stopped = false
        let watcher = CommandAutoStop(snapshot: { out in
            try bytes.write(to: out)
            return duration
        }, modes: modes, cli: cli, model: model, defaults: defaults) { stopped = true }
        let start = ProcessInfo.processInfo.systemUptime
        watcher.start()
        defer { watcher.cancel() }
        while !stopped && ProcessInfo.processInfo.systemUptime - start < 29 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try check(stopped, "real CLI did not stop on early match")
        print("Real CLI early match after", ProcessInfo.processInfo.systemUptime - start, "seconds")
    }

    @MainActor static func autoStop(_ modes: DictationModes) async throws {
        let defaults = modes.defaults
        defaults.set(0.2, forKey: "command_poll_seconds")
        defaults.set(0.1, forKey: "command_min_audio_seconds")
        defaults.set(1, forKey: "command_listen_timeout_seconds")
        defaults.set(0.15, forKey: "command_capture_silence_seconds")
        let cli = modes.directory.appendingPathComponent("cli")
        let model = modes.directory.appendingPathComponent("model")
        try Data().write(to: model)
        // A newly written executable can spend longer than the listening
        // deadline in the OS launch check. Warm it once, vary only the data.
        try """
        #!/bin/sh
        set -eu
        test "$1" = -m
        cat "$2" > "$9.txt"
        """.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let warmup = Process()
        warmup.executableURL = cli
        warmup.arguments = ["-m", model.path, "-f", "", "-l", "auto", "-otxt", "-of", model.path]
        try warmup.run()
        warmup.waitUntilExit()
        try check(warmup.terminationStatus == 0, "Mock command recognizer failed to start")
        func scenario(_ phrase: String, quiet: Double, enabled: Bool = true, cancel: Bool = false,
                      minAudio: Double = 0.1, earliest: Double, latest: Double) async throws {
            try phrase.write(to: model, atomically: true, encoding: .utf8)
            defaults.set(enabled, forKey: "command_auto_stop")
            defaults.set(minAudio, forKey: "command_min_audio_seconds")
            let start = ProcessInfo.processInfo.systemUptime
            var times = [Double]()
            let watcher = CommandAutoStop(snapshot: { wav in
                var samples = Data(repeating: 0, count: 44)
                samples.append(Data(repeating: 100, count: 3200))
                samples.append(Data(repeating: 0, count: Int(32000 * quiet)))
                try samples.write(to: wav)
                return 0.1 + quiet
            }, modes: modes, cli: cli.path, model: model.path, defaults: defaults) {
                times.append(ProcessInfo.processInfo.systemUptime - start)
            }
            watcher.start()
            if cancel { watcher.cancel() }
            while times.isEmpty && ProcessInfo.processInfo.systemUptime - start < latest {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            watcher.cancel()
            if !enabled || cancel { try check(times.isEmpty, "disabled/cancelled listener"); return }
            try check(times.count == 1 && (earliest...latest).contains(times[0]), "stop timing for \(phrase): \(times)")
        }
        try await scenario("paste that again", quiet: 0, earliest: 0.15, latest: 0.85)
        try await scenario("add a task unfinished", quiet: 0, earliest: 0.95, latest: 1.8)
        try await scenario("add a task complete", quiet: 0.2, earliest: 0.15, latest: 0.85)
        try await scenario("paste that again", quiet: 0, minAudio: 0.7, earliest: 0.95, latest: 1.8)
        defaults.set(0.2, forKey: "command_silence_timeout_seconds")
        try await scenario("no match", quiet: 0.25, earliest: 0.15, latest: 0.85)
        try await scenario("paste that again", quiet: 0, enabled: false, earliest: 0, latest: 0.4)
        try await scenario("paste that again", quiet: 0, cancel: true, earliest: 0, latest: 0.4)
    }
}
