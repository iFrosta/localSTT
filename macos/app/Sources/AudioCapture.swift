import AVFoundation
import CoreMedia
import Foundation

private enum AudioCaptureError: LocalizedError {
    case microphoneUnavailable(String)
    case microphonePermission
    case configuration
    case inactive
    case interrupted
    case invalidAudio
    case formatChanged
    case emptyRecording
    case recordingTooLong

    var errorDescription: String? {
        switch self {
        case .microphoneUnavailable(let uid) where uid.isEmpty: return "No default microphone is available."
        case .microphoneUnavailable(let uid): return "The selected microphone is unavailable (\(uid))."
        case .microphonePermission: return "Allow microphone access in System Settings before recording."
        case .configuration: return "Could not start capture from the selected microphone."
        case .inactive: return "The audio capture cannot perform that operation in its current state."
        case .interrupted: return "Capture from the selected microphone ended unexpectedly."
        case .invalidAudio: return "Could not convert microphone audio to 16 kHz mono PCM."
        case .formatChanged: return "The selected microphone changed audio format during capture."
        case .emptyRecording: return "The microphone produced no audio."
        case .recordingTooLong: return "The recording exceeds the WAV size limit."
        }
    }
}

/// A single recording. Request microphone permission before calling start().
/// Lifecycle calls are serialized. Asynchronous failures are delivered on the main queue.
final class AudioCapture: @unchecked Sendable {
    private enum State {
        case ready
        case recording(AudioCaptureWAVWriter)
        case failed(Error)
        case finished
    }

    private let url: URL
    private let microphoneUID: String
    private let onFailure: (Error) -> Void
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let controlQueue = DispatchQueue(label: "LocalSTT.AudioCapture.control")
    private let sampleQueue = DispatchQueue(label: "LocalSTT.AudioCapture.samples")
    private var state = State.ready
    private var observers: [NSObjectProtocol] = []

    init(url: URL, microphoneUID: String, onFailure: @escaping (Error) -> Void) throws {
        _ = try Self.microphone(for: microphoneUID)
        self.url = url
        self.microphoneUID = microphoneUID
        self.onFailure = onFailure
    }

    private static func microphone(for uid: String) throws -> AVCaptureDevice {
        let device = uid.isEmpty ? AVCaptureDevice.default(for: .audio) : AVCaptureDevice(uniqueID: uid)
        guard let device, device.isConnected, device.hasMediaType(.audio) else {
            throw AudioCaptureError.microphoneUnavailable(uid)
        }
        return device
    }

    func start() throws {
        try controlQueue.sync {
            guard case .ready = state else { throw AudioCaptureError.inactive }
            let device = try Self.microphone(for: microphoneUID)
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
                throw AudioCaptureError.microphonePermission
            }

            let input = try AVCaptureDeviceInput(device: device)
            let writer = try AudioCaptureWAVWriter(destination: url) { [weak self, controlQueue] error in
                controlQueue.async { [weak self] in self?.captureFailed(error) }
            }
            state = .recording(writer)

            do {
                try configure(input: input, writer: writer)
                observeFailures(device: device, writer: writer)
                session.startRunning()
                guard session.isRunning else { throw AudioCaptureError.configuration }
            } catch {
                state = .finished
                try endCapture(writer, publish: false)
                throw error
            }
        }
    }

    func stop() throws {
        try stop(normalizePeak: 0, maxGain: 1)
    }

    func stop(normalizePeak: Double, maxGain: Double, checkCancellation: () throws -> Void = {}) throws {
        try controlQueue.sync {
            switch state {
            case .recording(let writer):
                state = .finished
                try endCapture(writer, publish: true, normalizePeak: normalizePeak, maxGain: maxGain,
                               checkCancellation: checkCancellation)
            case .failed(let error):
                throw error
            case .ready, .finished:
                throw AudioCaptureError.inactive
            }
        }
    }

    func snapshot(to destination: URL) throws -> TimeInterval {
        let frames = try snapshot(to: destination, fromFrame: 0, maxFrames: .max)
        return Double(frames.count) / Double(AudioCaptureWAVWriter.sampleRate)
    }

    func snapshot(to destination: URL, fromFrame: Int64, maxFrames: Int64) throws -> Range<Int64> {
        let snapshot = try controlQueue.sync {
            guard case .recording(let writer) = state else { throw AudioCaptureError.inactive }
            return try sampleQueue.sync { try writer.prepareSnapshot(fromFrame: fromFrame, maxFrames: maxFrames) }
        }
        try snapshot.write(to: destination)
        return snapshot.frames
    }

    func cancel() {
        controlQueue.sync {
            let previous = state
            state = .finished
            if case .recording(let writer) = previous {
                try? endCapture(writer, publish: false)
            }
        }
    }

    deinit {
        if case .recording(let writer) = state {
            try? endCapture(writer, publish: false)
        }
    }

    private func configure(input: AVCaptureDeviceInput, writer: AudioCaptureWAVWriter) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { throw AudioCaptureError.configuration }
        session.addInput(input)
        output.audioSettings = nil
        guard session.canAddOutput(output) else { throw AudioCaptureError.configuration }
        session.addOutput(output)
        output.setSampleBufferDelegate(writer, queue: sampleQueue)
    }

    private func observeFailures(device: AVCaptureDevice, writer: AudioCaptureWAVWriter) {
        let center = NotificationCenter.default
        let observations: [(Notification.Name, AnyObject)] = [
            (AVCaptureSession.runtimeErrorNotification, session),
            (AVCaptureSession.wasInterruptedNotification, session),
            (AVCaptureSession.didStopRunningNotification, session),
            (AVCaptureDevice.wasDisconnectedNotification, device)
        ]
        observers = observations.map { name, object in
            center.addObserver(forName: name, object: object, queue: nil) { [weak writer, sampleQueue] note in
                let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error ?? AudioCaptureError.interrupted
                sampleQueue.async { [weak writer] in writer?.recordFailure(error) }
            }
        }
    }

    private func endCapture(_ writer: AudioCaptureWAVWriter, publish: Bool,
                            normalizePeak: Double = 0, maxGain: Double = 1,
                            checkCancellation: () throws -> Void = {}) throws {
        // Stop observing before stopRunning posts its normal did-stop notification.
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        if session.isRunning { session.stopRunning() }
        defer { output.setSampleBufferDelegate(nil, queue: nil) }
        try sampleQueue.sync {
            defer { writer.discard() }
            if let error = writer.failure { throw error }
            if publish {
                try writer.finish(normalizePeak: normalizePeak, maxGain: maxGain,
                                  checkCancellation: checkCancellation)
            }
        }
    }

    private func captureFailed(_ error: Error) {
        guard case .recording(let writer) = state else { return }
        state = .failed(error)
        try? endCapture(writer, publish: false)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.controlQueue.sync(execute: {
                if case .failed = self.state { return true }
                return false
            }) else { return }
            self.onFailure(error)
        }
    }
}

// After setup, the capture callback queue owns the converter and file. The same
// writer can also be exercised with PCM sample buffers without a capture device.
final class AudioCaptureWAVWriter: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    static let sampleRate = 16_000
    private static let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(sampleRate),
                                              channels: 1, interleaved: true)!
    private let destination: URL
    private let staging: URL
    private let onFailure: (Error) -> Void
    private let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
    private var file: FileHandle?
    private var converter: AVAudioConverter?
    private var inputBuffer: AVAudioPCMBuffer?
    private var framesWritten: Int64 = 0
    private var peak = 0
    private(set) var failure: Error?

    init(destination: URL, onFailure: @escaping (Error) -> Void) throws {
        self.destination = destination
        self.onFailure = onFailure
        staging = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).wav")
        super.init()
        do {
            file = try CaptureWAV.create(staging, frameCount: 0)
        } catch {
            discard()
            throw error
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard failure == nil else { return }
        do { try append(sampleBuffer) } catch { recordFailure(error) }
    }

    func recordFailure(_ error: Error) {
        guard failure == nil else { return }
        failure = error
        onFailure(error)
    }

    func append(_ sample: CMSampleBuffer) throws {
        let frameCount = CMSampleBufferGetNumSamples(sample)
        guard frameCount > 0 else { return }
        guard let description = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              asbd.pointee.mFormatID == kAudioFormatLinearPCM else {
            throw AudioCaptureError.invalidAudio
        }
        let format = AVAudioFormat(cmAudioFormatDescription: description)

        if let converter {
            guard converter.inputFormat == format else { throw AudioCaptureError.formatChanged }
        } else {
            guard let newConverter = AVAudioConverter(from: format, to: Self.format),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
                throw AudioCaptureError.invalidAudio
            }
            newConverter.downmix = true
            converter = newConverter
            inputBuffer = buffer
        }
        guard let buffer = inputBuffer else { throw AudioCaptureError.invalidAudio }

        // AVAudioConverter pulls input synchronously inside convert(to:).
        nonisolated(unsafe) let sample = sample
        nonisolated(unsafe) let input = buffer
        nonisolated(unsafe) var offset = 0
        nonisolated(unsafe) var copyError: OSStatus = noErr
        try convert { requested, status in
            guard offset < frameCount, copyError == noErr else {
                status.pointee = .noDataNow
                return nil
            }
            let count = min(Int(requested), frameCount - offset, Int(input.frameCapacity))
            input.frameLength = AVAudioFrameCount(count)
            copyError = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sample, at: Int32(offset), frameCount: Int32(count), into: input.mutableAudioBufferList
            )
            guard copyError == noErr else {
                status.pointee = .noDataNow
                return nil
            }
            offset += count
            status.pointee = .haveData
            return input
        }
        guard copyError == noErr, offset == frameCount else { throw AudioCaptureError.invalidAudio }
    }

    private func convert(_ provideInput: @escaping AVAudioConverterInputBlock) throws {
        guard let converter, let file else { throw AudioCaptureError.invalidAudio }
        while true {
            converted.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: converted, error: &error, withInputFrom: provideInput)
            if status == .error { throw error ?? AudioCaptureError.invalidAudio }
            if converted.frameLength > 0 {
                let count = Int(converted.frameLength)
                let newFrameCount = framesWritten + Int64(count)
                guard newFrameCount <= CaptureWAV.maxFrames else { throw AudioCaptureError.recordingTooLong }
                let samples = converted.int16ChannelData![0]
                try file.write(contentsOf: Data(bytes: samples, count: count * 2))
                for index in 0..<count {
                    peak = max(peak, abs(Int(samples[index])))
                }
                framesWritten = newFrameCount
            }
            if status == .inputRanDry || status == .endOfStream { return }
            guard status == .haveData, converted.frameLength > 0 else { throw AudioCaptureError.invalidAudio }
        }
    }

    func prepareSnapshot(fromFrame: Int64 = 0, maxFrames: Int64 = .max) throws -> CaptureWAVSnapshot {
        if let failure { throw failure }
        guard file != nil, fromFrame >= 0, maxFrames > 0 else { throw AudioCaptureError.inactive }
        let start = min(fromFrame, framesWritten)
        let count = min(maxFrames, framesWritten - start)
        // Opening an independent reader pins the staging inode across stop/cancel.
        // The committed PCM prefix is append-only, even during final gain processing.
        return try CaptureWAVSnapshot(source: staging, frames: start..<(start + count))
    }

    func finish(normalizePeak: Double = 0, maxGain: Double = 1,
                checkCancellation: () throws -> Void = {}) throws {
        guard let file else { throw AudioCaptureError.inactive }
        if let failure { throw failure }
        try checkCancellation()
        if converter != nil {
            try convert { _, status in
                status.pointee = .endOfStream
                return nil
            }
        }
        guard framesWritten > 0 else { throw AudioCaptureError.emptyRecording }
        let target = normalizePeak.isFinite ? min(1, max(0, normalizePeak)) : 0
        let cap = maxGain.isFinite ? max(1, maxGain) : 1
        let gain = peak > 0 ? min(cap, max(1, target * Double(Int16.max) / Double(peak))) : 1
        if gain > 1 {
            let snapshot = try prepareSnapshot()
            self.file = nil
            try file.close()
            defer { try? FileManager.default.removeItem(at: staging) }
            try snapshot.write(to: destination, gain: gain, checkCancellation: checkCancellation)
        } else {
            try file.seek(toOffset: 0)
            try file.write(contentsOf: CaptureWAV.header(frameCount: framesWritten))
            self.file = nil
            try file.close()
            try checkCancellation()
            try FileManager.default.moveItem(at: staging, to: destination)
        }
    }

    func discard() {
        close()
        try? FileManager.default.removeItem(at: staging)
    }

    private func close() {
        try? file?.close()
        file = nil
    }
}

private enum CaptureWAV {
    static let headerSize: UInt64 = 44
    static let maxFrames = (Int64(UInt32.max) - 36) / 2

    static func header(frameCount: Int64) -> Data {
        let bytes = UInt32(frameCount * 2)
        let rate = UInt32(AudioCaptureWAVWriter.sampleRate)
        var data = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ x: T) {
            withUnsafeBytes(of: x.littleEndian) { data.append(contentsOf: $0) }
        }
        append(36 + bytes)
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1)) // Linear PCM
        append(UInt16(1)) // Mono
        append(rate)
        append(rate * 2)
        append(UInt16(2)) // Bytes per frame
        append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(bytes)
        return data
    }

    static func create(_ url: URL, frameCount: Int64) throws -> FileHandle {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try output.write(contentsOf: header(frameCount: frameCount))
            return output
        } catch {
            try? output.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}

/// One reader, consumed on the caller's queue after the sample queue releases it.
final class CaptureWAVSnapshot {
    let frames: Range<Int64>
    private let input: FileHandle

    fileprivate init(source: URL, frames: Range<Int64>) throws {
        self.frames = frames
        input = try FileHandle(forReadingFrom: source)
    }

    func write(to destination: URL, gain: Double = 1, checkCancellation: () throws -> Void = {}) throws {
        try checkCancellation()
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).wav")
        let output = try CaptureWAV.create(staging, frameCount: Int64(frames.count))
        defer {
            try? output.close()
            try? FileManager.default.removeItem(at: staging)
        }
        try input.seek(toOffset: CaptureWAV.headerSize + UInt64(frames.lowerBound) * 2)
        var remaining = frames.count * 2
        while remaining > 0 {
            try checkCancellation()
            let count = min(remaining, 64 * 1024)
            guard var data = try input.read(upToCount: count), data.count == count else {
                throw AudioCaptureError.invalidAudio
            }
            if gain > 1 {
                data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                    for index in stride(from: 0, to: bytes.count, by: 2) {
                        let raw = UInt16(bytes[index]) | (UInt16(bytes[index + 1]) << 8)
                        let amplified = Int((Double(Int16(bitPattern: raw)) * gain).rounded())
                        let sample = UInt16(bitPattern: Int16(clamping: amplified))
                        bytes[index] = UInt8(truncatingIfNeeded: sample)
                        bytes[index + 1] = UInt8(sample >> 8)
                    }
                }
            }
            try output.write(contentsOf: data)
            remaining -= count
        }
        try output.close()
        try checkCancellation()
        try FileManager.default.moveItem(at: staging, to: destination)
    }
}
