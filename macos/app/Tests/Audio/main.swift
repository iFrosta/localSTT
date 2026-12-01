import AVFoundation
import CoreMedia
import Foundation

private enum TestError: Error {
    case check(String)
    case coreMedia(OSStatus)
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw TestError.check(message) }
}

private func expectError(_ message: String, _ operation: () throws -> Void) throws {
    do { try operation() } catch { return }
    throw TestError.check(message)
}

private func makeSample(_ format: AVAudioFormat, offset: Int, count: Int,
                        amplitude: Double = 0.6) throws -> CMSampleBuffer {
    let source = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
    source.frameLength = AVAudioFrameCount(count)
    for frame in 0..<count {
        let signal = sin(2 * Double.pi * 440 * Double(offset + frame) / format.sampleRate) * amplitude
        if let channels = source.floatChannelData {
            for channel in 0..<Int(format.channelCount) {
                channels[channel][frame * source.stride] = channel == 0 ? 0 : Float(signal)
            }
        } else {
            source.int16ChannelData![0][frame] = Int16(signal * Double(Int16.max))
        }
    }

    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(format.sampleRate)),
                                    presentationTimeStamp: CMTime(value: Int64(offset), timescale: Int32(format.sampleRate)),
                                    decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    let create = CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
                                      makeDataReadyCallback: nil, refcon: nil,
                                      formatDescription: format.formatDescription, sampleCount: count,
                                      sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                      sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
    guard create == noErr, let sample else { throw TestError.coreMedia(create) }
    let copy = CMSampleBufferSetDataBufferFromAudioBufferList(
        sample, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
        flags: 0, bufferList: source.audioBufferList
    )
    guard copy == noErr else { throw TestError.coreMedia(copy) }
    let ready = CMSampleBufferSetDataReady(sample)
    guard ready == noErr else { throw TestError.coreMedia(ready) }
    return sample
}

private func testConversion(_ directory: URL, rate: Double, channels: AVAudioChannelCount,
                            interleaved: Bool) throws {
    let url = directory.appendingPathComponent("audio-\(Int(rate)).wav")
    let writer = try AudioCaptureWAVWriter(destination: url) { _ in
        preconditionFailure("Unexpected capture failure")
    }
    defer { writer.discard() }

    let format = AVAudioFormat(commonFormat: channels == 1 ? .pcmFormatInt16 : .pcmFormatFloat32,
                               sampleRate: rate, channels: channels, interleaved: interleaved)!
    let totalFrames = Int(rate * 0.75)
    var offset = 0
    for size in [71, 8888, 257, totalFrames - 9216] {
        try writer.append(makeSample(format, offset: offset, count: size))
        offset += size
    }

    try check(!FileManager.default.fileExists(atPath: url.path), "WAV published while still recording")
    try writer.finish()
    let header = try Data(contentsOf: url).prefix(12)
    try check(header.prefix(4).elementsEqual("RIFF".utf8) && header.suffix(4).elementsEqual("WAVE".utf8),
              "Wrong file container or byte order")
    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
    try check(file.fileFormat.sampleRate == 16_000, "Wrong sample rate")
    try check(file.fileFormat.channelCount == 1, "Wrong channel count")
    try check(file.fileFormat.commonFormat == .pcmFormatInt16, "Wrong PCM type")
    try check(abs(file.length - Int64((Double(offset) * 16_000 / rate).rounded())) <= 1,
              "\(rate) Hz produced \(file.length) frames for \(offset) input frames")

    let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: pcm)
    let samples = pcm.int16ChannelData![0]
    let window = 128..<(Int(pcm.frameLength) - 128)
    let peak = window.map { abs(Int(samples[$0])) }.max() ?? 0
    let crossings = window.filter { samples[$0] >= 0 && samples[$0 - 1] < 0 }.count
    try check(peak > 4000, "Audio was silent or stereo input lost its right channel")
    let expectedCrossings = Double(window.count) * 440 / 16_000
    try check(abs(Double(crossings) - expectedCrossings) < 2, "Wrong tone frequency or repeated samples")
    print("Verified \(Int(rate)) Hz, \(channels) channel(s), \(file.length) WAV frames.")
}

private func readPCM(_ url: URL) throws -> [Int16] {
    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: buffer)
    return Array(UnsafeBufferPointer(start: buffer.int16ChannelData![0], count: Int(buffer.frameLength)))
}

private func testSnapshotsAndGain(_ directory: URL) throws {
    let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                               channels: 1, interleaved: true)!
    let final = directory.appendingPathComponent("normalized.wav")
    let first = directory.appendingPathComponent("snapshot.wav")
    let recent = directory.appendingPathComponent("window.wav")
    let writer = try AudioCaptureWAVWriter(destination: final) { _ in
        preconditionFailure("Unexpected capture failure")
    }
    defer { writer.discard() }
    try writer.append(makeSample(format, offset: 0, count: 1600))
    let snapshot = try writer.prepareSnapshot()
    try writer.append(makeSample(format, offset: 1600, count: 3200))
    let window = try writer.prepareSnapshot(fromFrame: 800, maxFrames: 2000)
    try window.write(to: recent)
    try expectError("Snapshot overwrote an existing WAV") { try snapshot.write(to: recent) }
    try check(!FileManager.default.fileExists(atPath: final.path), "Snapshot published the final WAV")

    try writer.finish(normalizePeak: 1, maxGain: 1.25)
    // The pinned snapshot remains readable after the raw staging inode is unlinked.
    try snapshot.write(to: first)
    let prefix = try readPCM(first)
    let samples = try readPCM(final)
    let chunk = try readPCM(recent)
    try check(snapshot.frames == 0..<1600 && prefix.count == 1600, "Snapshot length changed after stop")
    try check(window.frames == 800..<2800 && chunk.count == 2000, "Snapshot window is off by frames")
    try check(samples.count == 4800, "Normalization shortened the recording")
    try check(chunk.prefix(800).elementsEqual(prefix.suffix(800)), "Snapshot changed the original PCM")
    try check(samples.prefix(1600).elementsEqual(prefix.map { Int16((Double($0) * 1.25).rounded()) }),
              "Gain was not capped across the prefix")
    try check(samples[800..<2800].elementsEqual(chunk.map { Int16((Double($0) * 1.25).rounded()) }),
              "Gain was not applied across the complete window")

    for (name, target, expected) in [("target", 0.8, 0.8), ("loud", 0.35, 0.6)] {
        let destination = directory.appendingPathComponent(name + ".wav")
        let writer = try AudioCaptureWAVWriter(destination: destination) { _ in }
        defer { writer.discard() }
        try writer.append(makeSample(format, offset: 0, count: 1600, amplitude: 0.1))
        try writer.append(makeSample(format, offset: 1600, count: 1600))
        try writer.finish(normalizePeak: target, maxGain: 25)
        let output = try readPCM(destination)
        let peak = output.map { abs(Int($0)) }.max() ?? 0
        try check(abs(Double(peak) / Double(Int16.max) - expected) < 0.001, "Wrong peak for \(name)")
        let firstPeak = output.prefix(1600).map { abs(Int($0)) }.max() ?? 0
        try check(abs(Double(firstPeak) / Double(peak) - 1.0 / 6) < 0.001, "Gain varied across \(name)")
    }
}

private func testCancellationDuringNormalization(_ directory: URL) throws {
    let files = FileManager.default
    let folder = directory.appendingPathComponent("cancelled-normalization")
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    let final = folder.appendingPathComponent("audio.wav")
    let writer = try AudioCaptureWAVWriter(destination: final) { _ in
        preconditionFailure("Unexpected capture failure")
    }
    defer { writer.discard() }
    let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                               channels: 1, interleaved: true)!
    for offset in stride(from: 0, to: 48_000, by: 4_000) {
        try writer.append(makeSample(format, offset: offset, count: 4_000, amplitude: 0.1))
    }
    let raw = Set(try files.contentsOfDirectory(atPath: folder.path))
    var sawCopiedPCM = false
    do {
        try writer.finish(normalizePeak: 0.9, maxGain: 25, checkCancellation: {
            let entries = try files.contentsOfDirectory(atPath: folder.path)
            for entry in entries where !raw.contains(entry) {
                let staging = folder.appendingPathComponent(entry)
                let values = try staging.resourceValues(forKeys: [.fileSizeKey])
                if let size = values.fileSize, size > 44 {
                    sawCopiedPCM = true
                    throw CancellationError()
                }
            }
        })
        throw TestError.check("Cancelled normalization returned success")
    } catch is CancellationError {
        try check(sawCopiedPCM, "Normalization did not reach a PCM block")
    }
    let remaining = try files.contentsOfDirectory(atPath: folder.path)
    try check(remaining.isEmpty, "Cancelled normalization left staging or final WAV")
}

private func run() throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent("LocalSTT-AudioTests-\(UUID().uuidString)")
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: directory) }

    let url = directory.appendingPathComponent("cancelled.wav")
    let badUID = UUID().uuidString
    try expectError("Unknown UID accepted") {
        _ = try AudioCapture(url: url, microphoneUID: badUID) { _ in }
    }
    if let device = AVCaptureDevice.default(for: .audio) {
        for uid in ["", device.uniqueID] {
            let capture = try AudioCapture(url: url, microphoneUID: uid) { _ in
                preconditionFailure("Received a failure callback without starting capture")
            }
            capture.cancel()
            capture.cancel()
            try expectError("Cancelled capture could start") { try capture.start() }
            try expectError("Cancelled capture could stop") { try capture.stop() }
        }
    } else {
        try expectError("Missing default microphone accepted") {
            _ = try AudioCapture(url: url, microphoneUID: "") { _ in }
        }
    }

    var failureCount = 0
    let writer = try AudioCaptureWAVWriter(destination: url) { _ in failureCount += 1 }
    defer { writer.discard() }
    try expectError("Empty WAV finalized") { try writer.finish() }
    let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                               channels: 1, interleaved: true)!
    try writer.append(makeSample(format, offset: 0, count: 1600))
    writer.recordFailure(TestError.check("Simulated failure"))
    writer.recordFailure(TestError.check("Duplicate failure"))
    try check(failureCount == 1, "Failure callback was delivered more than once")
    try expectError("Snapshot accepted failed capture") { _ = try writer.prepareSnapshot() }
    writer.discard()
    let remainingFiles = try files.contentsOfDirectory(atPath: directory.path)
    try check(remainingFiles.isEmpty, "Discard left recording files")

    try testConversion(directory, rate: 44_100, channels: 2, interleaved: true)
    try testConversion(directory, rate: 48_000, channels: 2, interleaved: false)
    try testConversion(directory, rate: 16_000, channels: 1, interleaved: true)
    try testSnapshotsAndGain(directory)
    try testCancellationDuringNormalization(directory)
}

try run()
