import Foundation

@main
@MainActor
private struct LiveTests {
    private enum Failure: Error { case check(String) }

    private static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure.check(message) }
    }

    nonisolated private static let json = Data("""
    {"transcription":[{"text":" One two","tokens":[
      {"text":"[_BEG_]","offsets":{"from":0,"to":0}},
      {"text":" O","offsets":{"from":0,"to":100}},
      {"text":"ne","offsets":{"from":100,"to":250}},
      {"text":" two","offsets":{"from":400,"to":750}},
      {"text":"[_TT_40]","offsets":{"from":800,"to":800}}
    ]}]}
    """.utf8)

    nonisolated private static let tail = Data("""
    {"transcription":[{"text":" two three","tokens":[
      {"text":" two","offsets":{"from":100,"to":350}},
      {"text":" three","offsets":{"from":410,"to":550}}
    ]}]}
    """.utf8)

    private final class Snapshots: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0

        func write(_ wav: URL, start: Int64, maxFrames: Int64) throws -> Range<Int64> {
            lock.lock()
            defer { lock.unlock() }
            // After confirmation the cursor must advance by 250 ms, or 4,000 frames.
            if calls == 2, start != 4000 { throw Failure.check("Wrong live audio cursor") }
            if calls < 2 { try LiveTests.json.write(to: wav) }
            else if start == 4000 { try LiveTests.tail.write(to: wav) }
            else { try Data(#"{"transcription":[]}"#.utf8).write(to: wav) }
            calls += 1
            return start..<min(13_000 + Int64(calls) * 200, start + maxFrames)
        }

        func count() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return calls
        }
    }

    private static func awaitCondition(_ message: String, _ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(4)
        while !condition(), clock.now < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try check(condition(), message)
    }

    private static func makeCLI(in directory: URL, name: String, body: String) throws -> String {
        let cli = directory.appendingPathComponent(name)
        try ("#!/bin/sh\nset -eu\n" + body).write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        return cli.path
    }

    private static func runDelivery(cli: String, full: String, reject: Bool = false,
                                    loseFocus: Bool = false, focusLostAtFinish: Bool = false,
                                    cancel: Bool = false, expected: LiveCapture.FinalDelivery) async throws {
        let fixture = Snapshots()
        var delivered: [String] = []
        var focused = true
        let live = LiveCapture(snapshot: { try fixture.write($0, start: $1, maxFrames: $2) },
                               cli: cli, model: "", interval: 0.01,
                               canDeliver: { focused }, onConfirmed: {
            delivered.append($0)
            return !reject
        })
        defer { live.cancel() }
        live.start()
        try await awaitCondition("Two stable polls produced no confirmation", { !delivered.isEmpty })
        try check(delivered == ["One"], "Emitted speculative or duplicate words")
        if loseFocus {
            focused = false
            live.focusLost()
            focused = true
        }
        if cancel { live.cancel() } else { live.stop() }
        if focusLostAtFinish { focused = false }
        let count = fixture.count()
        try await Task.sleep(nanoseconds: 100_000_000)
        try check(fixture.count() == count, "Continued polling after stop")
        try check(delivered == ["One"], "Emitted stale text after stop")
        try check(live.finish(full) == expected, "Wrong final delivery for \(full)")
        try check(live.finish(full) == .none, "Final result could be delivered twice")
    }

    private static func runIncrementalDelivery(cli: String) async throws {
        let fixture = Snapshots()
        var delivered: [String] = []
        let live = LiveCapture(snapshot: { try fixture.write($0, start: $1, maxFrames: $2) },
                               cli: cli, model: "", interval: 0.02,
                               canDeliver: { true }, onConfirmed: { delivered.append($0); return true })
        defer { live.cancel() }
        live.start()
        try await awaitCondition("No stable word after advancing the cursor", { delivered.count >= 2 })
        live.stop()
        try check(delivered == ["One", " two"], "Second window repeated the committed prefix")
        try check(live.finish("One two three.") == .insert(" three."), "Final delivery duplicated live words")
    }

    private static func runFullFirstWindow(cli: String) async throws {
        // Recording already exceeds the window when the user releases the modifiers.
        let rate: Int64 = 16_000
        var delivered: [String] = []
        let live = LiveCapture(snapshot: { wav, start, limit in
            let words: String
            switch start {
            case 0:
                words = #"{"text":" first","tokens":[{"text":" first","offsets":{"from":100,"to":23000}}]}"#
            case 23 * rate:
                words = #"{"text":" second","tokens":[{"text":" second","offsets":{"from":2010,"to":2600}}]}"#
            default:
                throw Failure.check("Advanced past unconfirmed speech")
            }
            try Data(("{\"transcription\":[" + words + "]}").utf8).write(to: wav)
            return start..<min(start + limit, 51 * rate)
        }, cli: cli, model: "", interval: 0.01, canDeliver: { true }, onConfirmed: { delta in
            delivered.append(delta)
            return true
        })
        defer { live.cancel() }
        live.start()
        try await awaitCondition("Full first window stopped live confirmation", { delivered.count >= 2 })
        live.stop()
        try check(delivered == ["first", " second"], "Full-window recovery skipped or repeated words")
        try check(live.finish("first second third") == .insert(" third"), "Incorrect final suffix")
    }

    private static func runInFlightCancellation(in directory: URL, focusLost: Bool) async throws {
        let model = directory.appendingPathComponent("started-\(focusLost)")
        let cli = try makeCLI(in: directory, name: "blocked-\(focusLost)", body: """
        test "$1" = -m
        echo $$ > "$2"
        exec /bin/sleep 30
        """)
        let fixture = Snapshots()
        var delivered = false
        let live = LiveCapture(snapshot: { try fixture.write($0, start: $1, maxFrames: $2) },
                               cli: cli, model: model.path, interval: 0.01,
                               canDeliver: { true }, onConfirmed: { _ in delivered = true; return true })
        defer { live.cancel() }
        live.start()
        try await awaitCondition("Whisper mock never started", {
            (try? String(contentsOf: model, encoding: .utf8))?.trimmingCharacters(in: .newlines).isEmpty == false
        })
        let pid = Int32(try String(contentsOf: model, encoding: .utf8).trimmingCharacters(in: .newlines))!
        if focusLost { live.focusLost() } else { live.stop() }
        try await awaitCondition("Whisper child survived cancellation", { kill(pid, 0) == -1 && errno == ESRCH })
        try check(!delivered, "Delivered a cancelled result")
        try check(live.finish("full text") == (focusLost ? .clipboard("full text") : .insert("full text")),
                  "Wrong fallback while inference was in flight")
    }

    private static func runSnapshotCancellation(in directory: URL) async throws {
        let started = directory.appendingPathComponent("snapshot-started")
        let launched = directory.appendingPathComponent("process-launched")
        let cli = try makeCLI(in: directory, name: "unexpected launch", body: #"echo launched > "$2""#)
        let release = DispatchSemaphore(value: 0)
        let live = LiveCapture(snapshot: { wav, _, _ in
            try Data(wav.deletingLastPathComponent().path.utf8).write(to: started, options: .atomic)
            _ = release.wait(timeout: .now() + 5)
            try json.write(to: wav)
            return 0..<13_200
        }, cli: cli, model: launched.path, canDeliver: { true }, onConfirmed: { _ in
            preconditionFailure("Delivered after cancellation")
        })
        defer { live.cancel() }
        live.start()
        try await awaitCondition("Snapshot never started", { FileManager.default.fileExists(atPath: started.path) })
        let work = try String(contentsOf: started, encoding: .utf8)
        live.cancel()
        release.signal()
        try await awaitCondition("Snapshot work files were left behind", {
            !FileManager.default.fileExists(atPath: work)
        })
        try check(!FileManager.default.fileExists(atPath: launched.path), "Launched Whisper after cancellation")
    }

    static func main() async throws {
        // A second argument lets the same parser test read full JSON from the built CLI.
        if CommandLine.arguments.count == 3 {
            let input = URL(fileURLWithPath: CommandLine.arguments[1])
            let duration = Double(CommandLine.arguments[2])!
            let words = try LiveWhisperWord.decode(Data(contentsOf: input), duration: duration)
            try check(!words.isEmpty, "Real CLI returned no timed words")
            print("Verified \(words.count) timed words in \(input.lastPathComponent).")
            return
        }

        let parsed = try LiveWhisperWord.decode(json, duration: 0.82)
        try check(parsed == [LiveWhisperWord(text: "One", end: 0.25), LiveWhisperWord(text: "two", end: 0.75)],
                  "Incorrect token or timing assembly")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LocalSTT-LiveTests-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cli = try makeCLI(in: directory, name: "mock whisper cli", body: """
        full=0
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -ojf) full=1;;
                -f) shift; wav=$1;;
                -of) shift; prefix=$1;;
            esac
            shift
        done
        test "$full" = 1
        /bin/cat "$wav" > "$prefix.json"
        """)
        try await runDelivery(cli: cli, full: "One two.", expected: .insert(" two."))
        try await runDelivery(cli: cli, full: "One\ntwo.", expected: .insert("\ntwo."))
        try await runDelivery(cli: cli, full: "One", expected: .none)
        try await runDelivery(cli: cli, full: "Once upon a time.", expected: .clipboard("Once upon a time."))
        try await runDelivery(cli: cli, full: "One two.", reject: true, expected: .clipboard("One two."))
        try await runDelivery(cli: cli, full: "One two.", loseFocus: true, expected: .clipboard("One two."))
        try await runDelivery(cli: cli, full: "One two.", focusLostAtFinish: true, expected: .clipboard("One two."))
        try await runDelivery(cli: cli, full: "One two.", cancel: true, expected: .none)
        try await runIncrementalDelivery(cli: cli)
        try await runFullFirstWindow(cli: cli)
        try await runInFlightCancellation(in: directory, focusLost: false)
        try await runInFlightCancellation(in: directory, focusLost: true)
        try await runSnapshotCancellation(in: directory)
        print("Verified live confirmation, cancellation, focus loss and final reconciliation.")
    }
}
