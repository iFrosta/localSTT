import AVFoundation
import Darwin
import Foundation
import Network

private struct TestFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw TestFailure(message: message) }
}

private func fixture(_ path: URL, rate: Double, channels: AVAudioChannelCount) throws -> Data {
    let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate))!
    buffer.frameLength = buffer.frameCapacity
    for channel in 0..<Int(channels) {
        for index in 0..<Int(buffer.frameLength) {
            buffer.floatChannelData![channel][index] = Float(sin(Double(index) / 10) * 0.2)
        }
    }
    do {
        let file = try AVAudioFile(forWriting: path, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16
        ])
        try file.write(from: buffer)
    }
    return try Data(contentsOf: path)
}

private let boundary = "localstt-boundary"
private let endpoint = "/v1/audio/transcriptions"

private func form(_ audio: Data?, fields: [(String, String)] = []) -> Data {
    var body = Data()
    for (name, value) in fields {
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
    }
    if let audio {
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"./foo;bar.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(audio)
        body.append(Data("\r\n".utf8))
    }
    body.append(Data("--\(boundary)--\r\n".utf8))
    return body
}

private struct Reply {
    let status: Int
    let contentType: String
    let data: Data
    var text: String { String(decoding: data, as: UTF8.self) }
    var json: [String: Any] { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:] }
}

private func request(_ port: Int, _ path: String, body: Data? = nil, host: String = "127.0.0.1") async throws -> Reply {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 4
    configuration.timeoutIntervalForResource = 30
    configuration.connectionProxyDictionary = [:]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    var request = URLRequest(url: URL(string: "http://\(host):\(port)\(path)")!)
    if let body {
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\"\(boundary)\"", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
    }
    do {
        let (data, response) = try await session.data(for: request)
        let http = response as! HTTPURLResponse
        return Reply(status: http.statusCode, contentType: http.value(forHTTPHeaderField: "Content-Type") ?? "", data: data)
    } catch {
        throw TestFailure(message: "\(request.httpMethod ?? "?") \(host)\(path): \(error.localizedDescription)")
    }
}

private func raw(_ port: Int, pieces: [Data]) async -> String {
    await withCheckedContinuation { continuation in
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(port))!, using: .tcp)
        let queue = DispatchQueue(label: "LocalAPI test socket")
        var data = Data()
        var completed = false
        func finish() {
            guard !completed else { return }
            completed = true
            connection.stateUpdateHandler = nil
            connection.cancel()
            continuation.resume(returning: String(decoding: data, as: UTF8.self))
        }
        func read() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { next, _, done, error in
                if let next { data.append(next) }
                if done || error != nil { finish() } else { read() }
            }
        }
        func send(_ index: Int) {
            guard index < pieces.count else { return }
            connection.send(content: pieces[index], completion: .contentProcessed { error in
                if error != nil { finish() }
                else { queue.asyncAfter(deadline: .now() + .milliseconds(5)) { send(index + 1) } }
            })
        }
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: read(); send(0)
            case .failed, .cancelled: finish()
            default: break
            }
        }
        queue.asyncAfter(deadline: .now() + 5) { finish() }
        connection.start(queue: queue)
    }
}

private func unusedPort() throws -> Int {
    let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    try check(socket >= 0, "cannot create port selection socket")
    defer { close(socket) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    try withUnsafeMutablePointer(to: &address) {
        try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            try check(bind(socket, $0, length) == 0, "cannot select free port")
            try check(getsockname(socket, $0, &length) == 0, "cannot read selected port")
        }
    }
    return Int(UInt16(bigEndian: address.sin_port))
}

// Inspect the kernel listener so the negative bind check needs no LAN or loopback alias.
private func tcpListeners(_ port: Int) throws -> Set<String> {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
    process.arguments = ["-nP", "-a", "-p", String(getpid()), "-iTCP", "-sTCP:LISTEN", "-Fn"]
    let stdout = Pipe()
    process.standardOutput = stdout
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = stdout.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return Set(String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
        guard line.first == "n", line.hasSuffix(":\(port)") else { return nil }
        return String(line.dropFirst())
    })
}

private func run() async throws {
    let work = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let domain = "localstt.api.tests.\(UUID())"
    let defaults = UserDefaults(suiteName: domain)!
    defer { defaults.removePersistentDomain(forName: domain) }
    let port = try unusedPort()
    defaults.set(port, forKey: "api_port")
    let api = LocalAPI(defaults: defaults)
    defaults.set("invalid host", forKey: "api_host")
    do {
        try api.start()
        throw TestFailure(message: "invalid address was accepted")
    } catch is Failure {}
    defaults.removeObject(forKey: "api_host")
    defaults.set(65536, forKey: "api_port")
    do {
        try api.start()
        throw TestFailure(message: "invalid port was accepted")
    } catch is Failure {}
    defaults.set(port, forKey: "api_port")
    try api.start()
    defer { api.stop() }
    let defaultListeners = try tcpListeners(port)
    try check(defaultListeners == ["127.0.0.1:\(port)"], "default socket must bind IPv4 loopback only: \(defaultListeners)")

    do {
        let competing = LocalAPI(defaults: defaults)
        try competing.start()
        throw TestFailure(message: "busy port was accepted")
    } catch is NWError {}

    var response = try await request(port, "/health")
    try check(response.status == 503 && response.json["status"] as? String == "loading", "health before configuration")
    try check(response.json["python_required"] as? Bool == false, "local readiness metadata")
    response = try await request(port, endpoint, body: form(nil))
    try check(response.status == 503, "POST before configuration")
    response = try await request(port, "/metrics")
    try check(response.status == 200 && response.json["transcription_count"] as? Int == 0, "initial metrics")

    let cli = work.appendingPathComponent("fake-whisper")
    let model = work.appendingPathComponent("test.bin")
    let vad = work.appendingPathComponent("silero.bin")
    try Data().write(to: model)
    try Data().write(to: vad)
    let fake = #"""
    #!/bin/sh
    set -eu
    dir=$(dirname "$0")
    device=no
    vad=no
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -l) lang=$2; shift ;;
            -f) audio=$2; shift ;;
            -of) prefix=$2; shift ;;
            -ng) device=cpu ;;
            -vm) test "$2" -ef "$dir/silero.bin"; vad=yes; shift ;;
        esac
        shift
    done
    test "$device" = cpu
    test "$vad" = yes
    /usr/bin/afinfo "$audio" | /usr/bin/grep -Eq '1 ch, +16000 Hz'
    case "$lang" in auto) lang=ru ;; en|ru) ;; *) exit 5 ;; esac
    if [ -f "$dir/slow" ]; then
        : > "$dir/running"
        while [ -f "$dir/slow" ]; do /bin/sleep 0.02; done
    fi
    printf '{"model":{"ftype":8},"result":{"language":"%s"},"transcription":[{"text":" Привет"},{"text":" world "}]}' "$lang" > "$prefix.json"
    """#
    try fake.write(to: cli, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
    defaults.set(cli.path, forKey: "cli")
    defaults.set(model.path, forKey: "model")
    defaults.set(vad.path, forKey: "native_vad_path")
    defaults.set(true, forKey: "vad_filter")
    defaults.set("cpu", forKey: "device")
    defaults.set("en", forKey: "language")
    response = try await request(port, "/health")
    try check(response.status == 200 && response.json["device"] as? String == "cpu", "configured readiness")

    let mono = try fixture(work.appendingPathComponent("mono.wav"), rate: 16_000, channels: 1)
    let stereo = try fixture(work.appendingPathComponent("stereo.wav"), rate: 44_100, channels: 2)
    response = try await request(port, endpoint, body: form(mono))
    try check(response.status == 200, "WAV recognition: \(response.text)")
    try check(response.json["text"] as? String == "Привет world", "JSON transcript")
    try check(response.json["language"] as? String == "en" && response.json["duration"] as? Double == 1, "configured language and WAV duration")
    try check(response.json["compute_type"] as? String == "q5_0", "engine metadata")
    response = try await request(port, endpoint + "?response_format=text&language=en",
                                 body: form(stereo, fields: [("language", "autodetect")]))
    try check(response.status == 200 && response.contentType == "text/plain; charset=utf-8"
              && response.text == "Привет world", "stereo conversion and text response")
    response = try await request(port, endpoint, body: form(stereo, fields: [("language", "detect")]))
    try check(response.status == 200 && response.json["language"] as? String == "ru"
              && abs((response.json["duration"] as? Double ?? 0) - 1) < 0.01, "converted duration and detected language")

    for (body, status) in [
        (form(nil), 422), (form(Data()), 400), (form(Data("not audio".utf8)), 400),
        (form(mono, fields: [("response_format", "verbose_json")]), 400),
        (form(mono, fields: [("language", "bogus")]), 400), (Data("broken".utf8), 400)
    ] {
        response = try await request(port, endpoint, body: body)
        try check(response.status == status && response.json["error"] is String, "multipart error \(status): \(response.text)")
    }
    response = try await request(port, "/missing")
    try check(response.status == 404, "unknown route")

    let preamble = "POST \(endpoint) HTTP/1.1\r\nHost: localhost\r\n"
    var wire = await raw(port, pieces: [Data((preamble + "Content-Length: 134217729\r\n\r\n").utf8)])
    try check(wire.hasPrefix("HTTP/1.1 413"), "oversize length rejected before upload")
    wire = await raw(port, pieces: [Data((preamble + "Transfer-Encoding: chunked\r\n\r\n8000001\r\n").utf8)])
    try check(wire.hasPrefix("HTTP/1.1 413"), "oversize chunk rejected before upload")
    wire = await raw(port, pieces: [Data((preamble + "Content-Length: 0\r\nTransfer-Encoding: chunked\r\n\r\n").utf8)])
    try check(wire.hasPrefix("HTTP/1.1 400"), "ambiguous framing rejected")
    wire = await raw(port, pieces: [Data((preamble + "X-Large: " + String(repeating: "a", count: 16_384)).utf8)])
    try check(wire.hasPrefix("HTTP/1.1 431"), "oversize header rejected")
    let upload = form(mono)
    let chunked = preamble + "Content-Type: multipart/form-data; boundary=\(boundary)\r\nTransfer-Encoding: chunked\r\n\r\n"
    let chunks = [upload.prefix(73), upload.dropFirst(73)].map {
        Data((String($0.count, radix: 16) + "\r\n").utf8) + $0 + Data("\r\n".utf8)
    }
    wire = await raw(port, pieces: [Data(chunked.utf8)] + chunks + [Data("0\r\nX-Test: done\r\n\r\n".utf8)])
    try check(wire.hasPrefix("HTTP/1.1 200"), "chunked multipart request")

    let slow = work.appendingPathComponent("slow")
    try Data().write(to: slow)
    defer { try? FileManager.default.removeItem(at: slow) }
    let inFlight = Task { try await request(port, endpoint, body: form(mono)) }
    let running = work.appendingPathComponent("running").path
    for _ in 0..<100 {
        if FileManager.default.fileExists(atPath: running) { break }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    try check(FileManager.default.fileExists(atPath: running), "inference entered the CLI")
    response = try await request(port, "/health")
    try check(response.status == 200, "health during inference")
    api.record(audioSeconds: 2, processingSeconds: 1)
    response = try await request(port, "/metrics")
    try check(response.json["transcription_count"] as? Int == 5, "dictation metrics during API inference")
    response = try await request(port, endpoint, body: form(mono))
    try check(response.status == 503, "concurrent inference bounded")
    try FileManager.default.removeItem(at: slow)
    response = try await inFlight.value
    try check(response.status == 200, "in-flight transcription completed")
    response = try await request(port, "/metrics")
    try check(response.json["transcription_count"] as? Int == 6, "completed work and dictation metrics")
    try check(abs((response.json["total_audio_duration"] as? Double ?? 0) - 7) < 0.02, "total audio duration")
    let processing = response.json["average_processing_time"] as? Double ?? 0
    let factor = response.json["realtime_factor"] as? Double ?? 0
    try check(processing > 0 && factor > 0, "timing metrics")

    api.stop()
    defaults.set("0.0.0.0", forKey: "api_host")
    let alternatePort = try unusedPort()
    defaults.set(alternatePort, forKey: "api_port")
    try api.start()
    response = try await request(alternatePort, "/health")
    try check(response.status == 200, "explicit wildcard on changed port")
    let explicitListeners = try tcpListeners(alternatePort)
    try check(explicitListeners == ["*:\(alternatePort)"], "explicit wildcard socket: \(explicitListeners)")
    api.stop()
    defaults.set("::1", forKey: "api_host")
    try api.start()
    response = try await request(alternatePort, "/health", host: "[::1]")
    try check(response.status == 200, "explicit IPv6 loopback")
    let ipv6Listeners = try tcpListeners(alternatePort)
    try check(ipv6Listeners == ["[::1]:\(alternatePort)"], "explicit IPv6 listener: \(ipv6Listeners)")
    api.stop()

    if CommandLine.arguments.count == 5 {
        defaults.removeObject(forKey: "api_host")
        defaults.set(port, forKey: "api_port")
        defaults.set(CommandLine.arguments[2], forKey: "cli")
        defaults.set(CommandLine.arguments[3], forKey: "model")
        defaults.set(false, forKey: "vad_filter")
        defaults.removeObject(forKey: "device")
        try api.start()
        let audio = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[4]))
        response = try await request(port, endpoint, body: form(audio, fields: [("language", "en")]))
        try check(response.status == 200 && (response.json["text"] as? String)?.lowercased().contains("fellow americans") == true,
                  "real Whisper JFK sample: \(response.text)")
        print("Real Whisper transcription passed")
    }
    print("LocalAPI HTTP tests passed")
}

Task {
    do { try await run(); exit(EXIT_SUCCESS) }
    catch {
        FileHandle.standardError.write(Data("LocalAPI test failed: \(error.localizedDescription)\n".utf8))
        exit(EXIT_FAILURE)
    }
}
dispatchMain()
