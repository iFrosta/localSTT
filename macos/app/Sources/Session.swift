import Foundation

struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// All session transitions and completions run on the main queue.
final class Session {
    final class FinalizationCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        fileprivate func cancel() {
            lock.withLock { cancelled = true }
        }

        func check() throws {
            if lock.withLock({ cancelled }) { throw CancellationError() }
        }
    }

    enum Phase { case idle, preparing, recording, recognizing, delivering }
    private(set) var phase = Phase.idle
    private var current: UUID?
    private var stopWork: (() -> Void)?
    private let recordingFiles = FinalizedRecordingFiles()

    func begin() -> UUID? {
        guard phase == .idle else { return nil }
        let id = UUID()
        current = id
        phase = .preparing
        return id
    }

    func accepts(_ id: UUID) -> Bool { current == id }

    func recording(_ id: UUID, stop: @escaping () -> Void) {
        guard accepts(id), phase == .preparing else { return }
        phase = .recording
        stopWork = stop
    }

    func recognizing(_ id: UUID, stop: @escaping () -> Void) {
        guard accepts(id), phase == .recording else { return }
        phase = .recognizing
        stopWork = stop
    }

    @MainActor
    func finalizeRecording<Value: Sendable>(
        _ id: UUID,
        directory: URL,
        work: @escaping @Sendable (FinalizationCancellation) throws -> Value,
        onFailure: @escaping (Error) -> Void,
        launch: @escaping (Value) throws -> (() -> Void)
    ) {
        guard accepts(id), phase == .recording else { return }
        let files = recordingFiles
        files.track(directory)
        let cancellation = FinalizationCancellation()
        recognizing(id) { cancellation.cancel() }
        let worker = Task.detached(priority: .userInitiated) { try work(cancellation) }
        Task { [weak self] in
            let result = await worker.result
            // The finalizer owns the WAV until it returns, including after Esc.
            guard let self, self.accepts(id), self.phase == .recognizing else {
                files.discard(directory)
                return
            }
            do {
                // There is no suspension between checking the session and launching its child.
                let stop = try launch(result.get())
                if self.accepts(id), self.phase == .recognizing {
                    self.stopWork = stop
                } else {
                    stop()
                }
            } catch {
                files.discard(directory)
                if self.accepts(id) { onFailure(error) }
            }
        }
    }

    func discardRecording(_ directory: URL) {
        recordingFiles.discard(directory)
    }

    func shutdown() {
        cancel()
        recordingFiles.discardAll()
    }

    func delivering(_ id: UUID, stop: @escaping () -> Void) {
        guard accepts(id), phase == .recognizing else { return }
        phase = .delivering
        stopWork = stop
    }

    func finish(_ id: UUID, deliver: () -> Void) {
        guard accepts(id), phase == .recognizing || phase == .delivering else { return }
        reset()
        deliver()
    }

    func cancel() {
        let stop = stopWork
        reset()
        stop?()
    }

    private func reset() {
        current = nil
        phase = .idle
        stopWork = nil
    }
}

private final class FinalizedRecordingFiles: @unchecked Sendable {
    private let queue = DispatchQueue(label: "LocalSTT.RecordingFiles", qos: .utility)
    private var directories: Set<URL> = []

    func track(_ directory: URL) {
        queue.async { _ = self.directories.insert(directory) }
    }

    func discard(_ directory: URL) {
        queue.async {
            if self.directories.contains(directory) { self.remove(directory) }
        }
    }

    func discardAll() {
        queue.sync {
            for directory in directories { remove(directory) }
        }
    }

    private func remove(_ original: URL) {
        // On quit a writer or child can still have open files. Rename within
        // the parent first so neither can create another entry during removal.
        let detached = original.deletingLastPathComponent()
            .appendingPathComponent("LocalSTT-discard-\(UUID().uuidString)", isDirectory: true)
        var directory = original
        if rename(original.path, detached.path) == 0 {
            directories.remove(original)
            directories.insert(detached)
            directory = detached
        } else if errno == ENOENT {
            directories.remove(original)
            return
        }

        do {
            try FileManager.default.removeItem(at: directory)
            directories.remove(directory)
        } catch {
            NSLog("Could not remove temporary recording: %@", error.localizedDescription)
        }
    }
}
