import Foundation

@main @MainActor
private struct FinalizationTests {
    private static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(message) }
    }

    private static func waitFor(_ signal: DispatchSemaphore, _ message: String) async throws {
        try await waitUntil(message) { signal.wait(timeout: .now()) == .success }
    }

    private static func waitUntil(_ message: String, _ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while !condition() {
            try check(clock.now < deadline, message)
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    private static func testEsc(in root: URL, checkCancellation: Bool) async throws {
        let files = FileManager.default
        let directory = root.appendingPathComponent(String(checkCancellation))
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        let staging = directory.appendingPathComponent("audio.wav")
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let cancelled = DispatchSemaphore(value: 0)
        defer { release.signal() }

        let session = Session()
        let id = session.begin()!
        session.recording(id) { preconditionFailure("Called the synchronous capture stop after finalization began") }
        session.finalizeRecording(id, directory: directory, work: { cancellation in
            precondition(!Thread.isMainThread, "Finalization blocked the main thread")
            try Data([1]).write(to: staging)
            started.signal()
            guard release.wait(timeout: .now() + 10) == .success else { throw Failure("Esc could not run") }
            if checkCancellation {
                do { try cancellation.check() }
                catch { cancelled.signal(); throw error }
            }
            // Also simulate a successful finalizer that passed its last check before Esc.
            try Data([2]).write(to: staging)
            return 42
        }, onFailure: { _ in
            preconditionFailure("Reported a late finalization error")
        }, launch: { _ in
            preconditionFailure("Launched Whisper after Esc")
        })

        try await waitFor(started, "Finalizer never started")
        try check(session.phase == .recognizing && session.begin() == nil, "Finalizing session was not busy")
        session.cancel()
        try check(session.phase == .idle, "Esc did not reset the session immediately")
        try check(files.fileExists(atPath: staging.path), "Esc removed files still owned by the worker")
        let next = session.begin()!
        release.signal()
        if checkCancellation { try await waitFor(cancelled, "Worker failed to observe Esc") }
        try await waitUntil("Cancelled finalization left its directory behind") {
            !files.fileExists(atPath: directory.path)
        }
        try check(session.accepts(next) && session.phase == .preparing, "Stale result changed the next session")
        session.cancel()
    }

    private static func testLaunchAndCancel(in root: URL) async throws {
        let directory = root.appendingPathComponent("launched")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let launched = DispatchSemaphore(value: 0)
        let session = Session()
        let id = session.begin()!
        var terminated = false
        session.recording(id) {}
        session.finalizeRecording(id, directory: directory, work: { _ in 2.5 }, onFailure: { error in
            preconditionFailure("Unexpected finalization error: \(error)")
        }, launch: { duration in
            precondition(Thread.isMainThread && duration == 2.5)
            launched.signal()
            return { terminated = true }
        })
        try await waitFor(launched, "Successful finalization did not start recognition")
        session.cancel()
        try check(terminated && session.phase == .idle, "Esc did not stop the child after launch")
        try check(FileManager.default.fileExists(atPath: directory.path), "Esc removed files before child exit")
        session.discardRecording(directory)
    }

    private static func testLaunchFailure(in root: URL) async throws {
        let directory = root.appendingPathComponent("launch-failed")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let session = Session()
        let id = session.begin()!
        var reported: String?
        session.recording(id) {}
        session.finalizeRecording(id, directory: directory, work: { _ in 2.5 }, onFailure: { error in
            reported = error.localizedDescription
            session.cancel()
        }, launch: { _ in
            throw Failure("Could not launch Whisper")
        })
        try await waitUntil("Failed launch did not clean up") {
            !FileManager.default.fileExists(atPath: directory.path)
        }
        try check(reported == "Could not launch Whisper" && session.phase == .idle, "Failed launch was not reported")
    }

    private static func testShutdown(in root: URL, whileRecognizing: Bool) async throws {
        let files = FileManager.default
        let folder = root.appendingPathComponent("shutdown-\(whileRecognizing)")
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        let session = Session()
        let release = DispatchSemaphore(value: 0)
        let started = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        defer { release.signal(); release.signal() }

        func startBlockedFinalization(_ name: String) throws {
            let directory = folder.appendingPathComponent(name)
            try files.createDirectory(at: directory, withIntermediateDirectories: false)
            let id = session.begin()!
            session.recording(id) { preconditionFailure("Did not switch cancellation to the worker") }
            session.finalizeRecording(id, directory: directory, work: { _ in
                let wav = directory.appendingPathComponent("audio.wav")
                try Data([1]).write(to: wav)
                started.signal()
                guard release.wait(timeout: .now() + 10) == .success else { throw Failure("Quit waited for the worker") }
                defer { finished.signal() }
                let late = directory.appendingPathComponent("late.wav")
                precondition((try? Data([2]).write(to: late)) == nil, "Worker recreated files after quit")
                return 1.0
            }, onFailure: { _ in
                preconditionFailure("Reported an error after quit")
            }, launch: { _ in
                preconditionFailure("Launched Whisper after quit")
            })
        }

        try startBlockedFinalization("cancelled-by-esc")
        try await waitFor(started, "First finalizer did not start")
        session.cancel()
        let child = Process()
        if whileRecognizing {
            let directory = folder.appendingPathComponent("recognizing")
            try files.createDirectory(at: directory, withIntermediateDirectories: false)
            let id = session.begin()!
            let launched = DispatchSemaphore(value: 0)
            session.recording(id) {}
            session.finalizeRecording(id, directory: directory, work: { _ in
                try Data([1]).write(to: directory.appendingPathComponent("audio.wav"))
                return 1.0
            }, onFailure: { error in
                preconditionFailure("Unexpected launch failure: \(error)")
            }, launch: { _ in
                child.executableURL = URL(fileURLWithPath: "/bin/sleep")
                child.arguments = ["30"]
                try child.run()
                launched.signal()
                return { if child.isRunning { child.terminate() } }
            })
            try await waitFor(launched, "Child never entered recognition")
        } else {
            try startBlockedFinalization("finalizing")
            try await waitFor(started, "Second finalizer did not start")
        }

        session.shutdown()
        let entries = try files.contentsOfDirectory(atPath: folder.path)
        try check(session.phase == .idle && entries.isEmpty, "Quit returned with recordings on disk")
        release.signal()
        try await waitFor(finished, "Earlier finalizer did not exit after quit")
        if whileRecognizing {
            try await waitUntil("Quit did not stop the recognition child") { !child.isRunning }
        } else {
            release.signal()
            try await waitFor(finished, "Current finalizer did not exit after quit")
        }
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LocalSTT-FinalizationTests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try await testEsc(in: root, checkCancellation: true)
        try await testEsc(in: root, checkCancellation: false)
        try await testLaunchAndCancel(in: root)
        try await testLaunchFailure(in: root)
        try await testShutdown(in: root, whileRecognizing: false)
        try await testShutdown(in: root, whileRecognizing: true)
        print("Verified responsive Esc, cancellation before and after launch, and synchronous quit cleanup.")
    }
}
