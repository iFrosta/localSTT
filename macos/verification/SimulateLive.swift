import Foundation

/// Replay a canonical 16 kHz mono evaluation WAV against the production live decoder.
/// No microphone, event posting, clipboard or history access.
@main
struct SimulateLive {
    @MainActor static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data(error.localizedDescription.utf8))
            exit(1)
        }
    }

    @MainActor private static func run() async throws {
        let args = CommandLine.arguments
        guard args.count == 8, let beam = Int(args[4]), let finalTime = Double(args[7]) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let source = URL(fileURLWithPath: args[5])
        let frames = Int64(try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) / 2 - 22
        guard frames > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let duration = Double(frames) / 16000
        let finalText = try String(contentsOfFile: args[6], encoding: .utf8)
        var typed = "", lags: [Double] = []
        let start = ProcessInfo.processInfo.systemUptime
        let live = LiveCapture(snapshot: { destination, from, limit in
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            let to = min(frames, from + limit, Int64(elapsed * 16000))
            guard to > from else { return from..<from }
            try CaptureWAVSnapshot(source: source, frames: from..<to).write(to: destination)
            return from..<to
        }, cli: args[1], model: args[2], language: args[3], beamSize: beam, interval: 1,
           canDeliver: { true }, onConfirmed: { typed += $0; return true })
        live.measureConfirmation = { end in
            lags.append(max(0, ProcessInfo.processInfo.systemUptime - start - end))
        }
        live.start()
        try await Task.sleep(nanoseconds: UInt64(duration * 1e9))
        live.stop()
        switch live.finish(finalText) {
        case .insert(let tail):
            typed += tail
            lags.append(finalTime)
        case .none, .clipboard:
            break // Only text the user would see in the editor counts.
        }
        let result = try JSONSerialization.data(withJSONObject: ["text": typed, "lag": lags])
        FileHandle.standardOutput.write(result)
    }
}
