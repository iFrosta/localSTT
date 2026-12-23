import AVFoundation
import Darwin
import Foundation
import Network

final class LocalAPI {
    static let defaultHost = "127.0.0.1"
    static let defaultPort = 7777

    fileprivate static let maxBody = 128 * 1024 * 1024
    fileprivate static let maxHeader = 16 * 1024
    private static let maxConnections = 4

    private let defaults: UserDefaults
    private let queue = DispatchQueue(label: "LocalSTT.HTTP")
    private let worker = DispatchQueue(label: "LocalSTT.HTTP.transcription", qos: .userInitiated)
    private var listener: NWListener?
    private var clients = [UUID: APIConnection]()
    private var transcribing = false
    private var count = 0
    private var duration = 0.0
    private var processing = 0.0

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    deinit { listener?.cancel(); clients.values.forEach { $0.close() } }

    /// Call from the app lifecycle thread. Returns after the configured address is bound.
    func start() throws {
        if queue.sync(execute: { listener != nil }) { return }
        let configuredHost = defaults.object(forKey: "api_host") ?? Self.defaultHost
        let configuredPort = defaults.object(forKey: "api_port") ?? Self.defaultPort
        guard let address = configuredHost as? String else { throw Failure("Invalid API address.") }
        let host: NWEndpoint.Host
        if address == "localhost" { host = .ipv4(.loopback) }
        else if let ip = IPv4Address(address) { host = .ipv4(ip) }
        else if let ip = IPv6Address(address) { host = .ipv6(ip) }
        else { throw Failure("API host must be an IPv4 or IPv6 address, or localhost.") }
        guard let number = configuredPort as? Int, (1...65535).contains(number),
              let port = NWEndpoint.Port(rawValue: UInt16(number)) else {
            throw Failure("API port must be an integer from 1 to 65535.")
        }

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: host, port: port)
        let candidate = try NWListener(using: parameters)
        let startup = DispatchSemaphore(value: 0)
        var bindError: Error?
        queue.sync {
            listener = candidate
            candidate.stateUpdateHandler = { [weak candidate] state in
                switch state {
                case .ready: break
                case .waiting(let error), .failed(let error): bindError = error
                default: return
                }
                candidate?.stateUpdateHandler = nil
                startup.signal()
            }
            candidate.newConnectionHandler = { [weak self, weak candidate] connection in
                guard let self, let candidate, self.listener === candidate, self.clients.count < Self.maxConnections else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
            candidate.start(queue: queue)
        }
        guard startup.wait(timeout: .now() + 5) == .success else {
            stop()
            throw Failure("Timed out binding the local API.")
        }
        if let bindError {
            stop()
            throw bindError
        }
    }

    /// Stops listening and closes clients. A running inference releases its files when it exits.
    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            let open = clients.values
            clients.removeAll()
            open.forEach { $0.close() }
        }
    }

    func record(audioSeconds: Double, processingSeconds: Double) {
        queue.async { self.updateMetrics(audioSeconds, processingSeconds) }
    }

    private func updateMetrics(_ audio: Double, _ time: Double) {
        guard audio.isFinite, time.isFinite, audio >= 0, time >= 0 else { return }
        count += 1
        duration += audio
        processing += time
    }

    private func accept(_ connection: NWConnection) {
        let id = UUID()
        let client = APIConnection(connection, queue: queue)
        clients[id] = client
        client.onClose = { [weak self] in self?.clients.removeValue(forKey: id) }
        client.onRequest = { [weak self, weak client] head, body in
            guard let self, let client else { return }
            self.handle(head, body: body, client: client)
        }
        client.start()
    }

    private func handle(_ head: APIRequest, body: Data, client: APIConnection) {
        switch (head.method, head.path) {
        case ("GET", "/health"):
            do {
                let engine = try APIEngine(defaults)
                var health = engine.metadata
                health["status"] = "ok"
                health["language"] = engine.language
                health["version"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? ""
                health["copy_to_clipboard"] = defaults.bool(forKey: "copyToClipboard")
                health["live_dictation"] = defaults.bool(forKey: "live_dictation")
                client.send(.json(200, health))
            } catch {
                client.send(.json(503, ["status": "loading", "python_required": false]))
            }
        case ("GET", "/metrics"):
            client.send(.json(200, [
                "transcription_count": count, "total_audio_duration": duration,
                "average_processing_time": count == 0 ? 0 : processing / Double(count),
                "realtime_factor": duration == 0 ? 0 : processing / duration
            ]))
        case ("POST", "/v1/audio/transcriptions"):
            transcribe(head, body: body, client: client)
        default:
            client.send(.error(404, "Not found"))
        }
    }

    private func transcribe(_ head: APIRequest, body: Data, client: APIConnection) {
        guard let engine = try? APIEngine(defaults) else {
            client.send(.error(503, "Model is not ready"))
            return
        }
        guard !transcribing else {
            client.send(.error(503, "Transcription is busy"))
            return
        }
        transcribing = true
        client.waitForTranscription()
        worker.async { [weak self, weak client] in
            let result = Result { try engine.transcribe(head, body: body) }
            self?.queue.async { [weak self, weak client] in
                guard let self else { return }
                self.transcribing = false
                switch result {
                case .success(let output):
                    self.updateMetrics(output.duration, output.processing)
                    client?.send(output.response)
                case .failure(let error as APIError):
                    client?.send(.error(error.status, error.message))
                case .failure:
                    client?.send(.error(500, "Internal service error"))
                }
            }
        }
    }
}

private struct APIError: Error {
    let status: Int
    let message: String

    init(_ status: Int, _ message: String) {
        self.status = status
        self.message = message
    }
}

private struct APIResponse {
    let status: Int
    let contentType: String
    let body: Data

    static func json(_ status: Int, _ fields: [String: Any]) -> Self {
        guard let data = try? JSONSerialization.data(withJSONObject: fields) else {
            return Self(status: 500, contentType: "application/json", body: Data(#"{"error":"Internal service error"}"#.utf8))
        }
        return Self(status: status, contentType: "application/json", body: data)
    }

    static func error(_ status: Int, _ message: String) -> Self { json(status, ["error": message]) }

    var wire: Data {
        let reasons = [200: "OK", 400: "Bad Request", 404: "Not Found", 408: "Request Timeout",
                       413: "Payload Too Large", 417: "Expectation Failed", 422: "Unprocessable Content",
                       431: "Request Header Fields Too Large", 500: "Internal Server Error",
                       503: "Service Unavailable", 504: "Gateway Timeout"]
        let header = "HTTP/1.1 \(status) \(reasons[status] ?? "Error")\r\nContent-Type: \(contentType)\r\n"
            + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Data(header.utf8) + body
    }
}

private let crlf = Data("\r\n".utf8)
private let headerEnd = Data("\r\n\r\n".utf8)

private struct APIRequest {
    enum Framing { case length(Int), chunked }
    let method: String
    let path: String
    let query: [URLQueryItem]
    let headers: [String: String]
    let framing: Framing

    init(_ bytes: Data) throws {
        let malformed = APIError(400, "Malformed HTTP request")
        guard let head = String(data: bytes, encoding: .utf8) else { throw malformed }
        let lines = head.components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard start.count == 3, start[2] == "HTTP/1.0" || start[2] == "HTTP/1.1",
              start[1].first == "/", let target = URLComponents(string: String(start[1])),
              target.host == nil, target.fragment == nil else { throw malformed }
        method = String(start[0])
        path = target.percentEncodedPath
        query = target.queryItems ?? []
        var fields = [String: String]()
        for line in lines.dropFirst() {
            guard let separator = line.firstIndex(of: ":") else { throw malformed }
            let name = line[..<separator].lowercased()
            guard !name.isEmpty, name.utf8.allSatisfy({
                (97...122).contains($0) || (48...57).contains($0) || "!#$%&'*+-.^_`|~".utf8.contains($0)
            }) else { throw malformed }
            let value = line[line.index(after: separator)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            guard !value.utf8.contains(where: { ($0 < 32 && $0 != 9) || $0 == 127 }) else { throw malformed }
            if fields[name] != nil {
                guard !["content-length", "transfer-encoding", "expect", "content-type"].contains(name) else { throw malformed }
            } else {
                fields[name] = value
            }
        }
        headers = fields
        if let transfer = fields["transfer-encoding"] {
            guard transfer.lowercased() == "chunked", fields["content-length"] == nil else { throw malformed }
            framing = .chunked
        } else if let length = fields["content-length"] {
            guard !length.isEmpty, length.utf8.allSatisfy({ (48...57).contains($0) }) else { throw malformed }
            guard let size = Int(length), size <= LocalAPI.maxBody else { throw APIError(413, "Request body is too large") }
            framing = .length(size)
        } else {
            framing = .length(0)
        }
        if let expect = fields["expect"], expect.lowercased() != "100-continue" {
            throw APIError(417, "Unsupported expectation")
        }
    }
}

private final class APIConnection {
    private enum Chunk { case size, data(Int), terminator, trailers }
    private let connection: NWConnection
    private let queue: DispatchQueue
    private var deadline: DispatchWorkItem?
    private var request: APIRequest?
    private var buffer = Data()
    private var body = Data()
    private var chunk = Chunk.size
    private var chunkOverhead = 0
    private var closed = false
    private var responding = false

    var onRequest: ((APIRequest, Data) -> Void)?
    var onClose: (() -> Void)?

    init(_ connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    func start() {
        timeout(30) { $0.send(.error(408, "Request timed out")) }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        connection.start(queue: queue)
        receive()
    }

    func close() {
        guard !closed else { return }
        closed = true
        deadline?.cancel()
        connection.cancel()
        onClose?()
    }

    func waitForTranscription() {
        timeout(360) { $0.send(.error(504, "Transcription timed out")) }
    }

    func send(_ response: APIResponse) {
        guard !closed, !responding else { return }
        responding = true
        timeout(30) { $0.close() }
        connection.send(content: response.wire, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] _ in self?.close() })
    }

    private func timeout(_ seconds: Int, action: @escaping (APIConnection) -> Void) {
        deadline?.cancel()
        let work = DispatchWorkItem { [weak self] in
            if let self { action(self) }
        }
        deadline = work
        queue.asyncAfter(deadline: .now() + .seconds(seconds), execute: work)
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, eof, error in
            guard let self, !self.closed, !self.responding else { return }
            if error != nil { self.close(); return }
            if let data { self.buffer.append(data) }
            do {
                if try self.consume() { return }
                if eof {
                    self.send(.error(400, "Incomplete HTTP request"))
                } else {
                    self.receive()
                }
            } catch let error as APIError {
                self.send(.error(error.status, error.message))
            } catch {
                self.send(.error(500, "Internal service error"))
            }
        }
    }

    private func consume() throws -> Bool {
        if request == nil {
            guard let end = buffer.range(of: headerEnd) else {
                if buffer.count > LocalAPI.maxHeader { throw APIError(431, "Request headers are too large") }
                return false
            }
            guard end.upperBound - buffer.startIndex <= LocalAPI.maxHeader else {
                throw APIError(431, "Request headers are too large")
            }
            let head = try APIRequest(buffer[..<end.lowerBound])
            buffer.removeFirst(end.upperBound - buffer.startIndex)
            request = head
            if head.headers["expect"] != nil {
                connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
            }
        }
        guard let request else { return false }
        switch request.framing {
        case .length(let size):
            let amount = min(buffer.count, size - body.count)
            body.append(contentsOf: buffer.prefix(amount))
            buffer.removeAll(keepingCapacity: false)
            guard body.count == size else { return false }
        case .chunked:
            guard try consumeChunks() else { return false }
        }
        deadline?.cancel()
        let completed = body
        body = Data()
        buffer = Data()
        onRequest?(request, completed)
        return true
    }

    private func consumeChunks() throws -> Bool {
        let malformed = APIError(400, "Malformed chunked body")
        while !buffer.isEmpty {
            switch chunk {
            case .size, .trailers:
                guard let lineEnd = buffer.range(of: crlf) else {
                    if buffer.count > 1024 { throw malformed }
                    return false
                }
                let length = lineEnd.lowerBound - buffer.startIndex
                guard length <= 1024 else { throw malformed }
                let line = buffer.prefix(length)
                buffer.removeFirst(length + 2)
                chunkOverhead += length + 2
                guard chunkOverhead <= 1024 * 1024 else { throw APIError(413, "Chunk framing is too large") }
                if case .trailers = chunk {
                    if line.isEmpty { return true }
                    guard line.contains(58) else { throw malformed }
                    continue
                }
                let hex = line.prefix { $0 != 59 }
                guard !hex.isEmpty, hex.allSatisfy({
                    (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
                }) else { throw malformed }
                guard let size = Int(String(decoding: hex, as: UTF8.self), radix: 16),
                      size <= LocalAPI.maxBody - body.count else {
                    throw APIError(413, "Request body is too large")
                }
                chunk = size == 0 ? .trailers : .data(size)
            case .data(let remaining):
                let amount = min(remaining, buffer.count)
                body.append(contentsOf: buffer.prefix(amount))
                buffer.removeFirst(amount)
                chunk = amount == remaining ? .terminator : .data(remaining - amount)
            case .terminator:
                guard buffer.count >= crlf.count else { return false }
                guard buffer.starts(with: crlf) else { throw malformed }
                buffer.removeFirst(crlf.count)
                chunk = .size
            }
        }
        return false
    }
}

private struct APIUpload {
    var fields = [String: String]()
    var audio: Data?

    init(contentType: String?, body: Data) throws {
        guard let contentType, contentType.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespaces).lowercased() == "multipart/form-data" else { return }
        let invalid = APIError(400, "Invalid multipart upload")
        guard let boundary = Self.parameter("boundary", in: contentType), (1...70).contains(boundary.utf8.count),
              boundary.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                      || "'()+_,-./:=? ".utf8.contains($0)
              }), boundary.last != " " else { throw invalid }
        let marker = Data(("--" + boundary).utf8)
        let separator = crlf + marker
        let closing = Data("--".utf8)
        guard body.starts(with: marker) else { throw invalid }
        var cursor = body.startIndex + marker.count
        for _ in 0...64 {
            let suffix = body[cursor...]
            if suffix.starts(with: closing) {
                guard suffix.count == 2 || suffix.dropFirst(2).starts(with: crlf) else { throw invalid }
                return
            }
            guard suffix.starts(with: crlf) else { throw invalid }
            cursor += 2
            let headerLimit = min(cursor + LocalAPI.maxHeader, body.endIndex)
            guard let end = body.range(of: headerEnd, in: cursor..<headerLimit),
                  let headers = String(data: body[cursor..<end.lowerBound], encoding: .utf8) else { throw invalid }
            let dispositions = headers.components(separatedBy: "\r\n").compactMap { line -> String? in
                guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == "content-disposition" else { return nil }
                return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            guard dispositions.count == 1, let disposition = dispositions.first,
                  disposition.split(separator: ";", maxSplits: 1).first?.lowercased() == "form-data",
                  let name = Self.parameter("name", in: disposition) else { throw invalid }

            let start = end.upperBound
            var search = start
            var partEnd: Range<Data.Index>?
            while let next = body.range(of: separator, in: search..<body.endIndex) {
                let tail = body[next.upperBound...]
                if tail.starts(with: crlf) || (tail.starts(with: closing)
                    && (tail.count == 2 || tail.dropFirst(2).starts(with: crlf))) {
                    partEnd = next
                    break
                }
                search = next.lowerBound + 1
            }
            guard let partEnd else { throw invalid }
            let value = body[start..<partEnd.lowerBound]
            switch name {
            case "file":
                if audio == nil { audio = value }
            case "language", "response_format":
                if fields[name] == nil {
                    guard value.count <= 256, let decoded = String(data: value, encoding: .utf8) else { throw invalid }
                    fields[name] = decoded
                }
            default: break
            }
            cursor = partEnd.upperBound
        }
        throw invalid
    }

    private static func parameter(_ key: String, in value: String) -> String? {
        var segments = [String]()
        var segment = ""
        var quoted = false
        var escaped = false
        for char in value {
            if escaped {
                segment.append(char)
                escaped = false
            } else if char == "\\" && quoted {
                escaped = true
            } else if char == "\"" {
                quoted.toggle()
            } else if char == ";" && !quoted {
                segments.append(segment)
                segment = ""
            } else {
                segment.append(char)
            }
        }
        guard !quoted, !escaped else { return nil }
        segments.append(segment)
        for parameter in segments.dropFirst() {
            let pair = parameter.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if pair.count == 2, pair[0].trimmingCharacters(in: .whitespaces).lowercased() == key {
                return pair[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }
}

private struct APIEngine {
    struct Output {
        let response: APIResponse
        let duration: Double
        let processing: Double
    }

    let cli: String
    let model: String
    let language: String
    let beam: Int
    let threads: Int
    let runtime: [String]
    let allowedLanguages: [String]

    init(_ defaults: UserDefaults) throws {
        let paths = RuntimePaths()
        cli = paths.path(.cli, in: defaults)
        model = paths.path(.model, in: defaults)
        language = defaults.string(forKey: "language") ?? "auto"
        beam = min(32, max(1, defaults.object(forKey: "beamSize") as? Int ?? 5))
        threads = min(64, max(1, defaults.object(forKey: "threads") as? Int ?? 4))
        try Whisper.validate(cli: cli, model: model)
        allowedLanguages = Whisper.allowedLanguages(in: defaults)
        runtime = try Whisper.runtimeArguments(model: model, defaults: defaults)
    }

    var metadata: [String: Any] {
        [
            "backend": "whisper.cpp", "model": URL(fileURLWithPath: model).deletingPathExtension().lastPathComponent,
            "model_path": model, "device": runtime.contains("-ng") ? "cpu" : "auto", "python_required": false
        ]
    }

    func transcribe(_ head: APIRequest, body: Data) throws -> Output {
        let upload = try APIUpload(contentType: head.headers["content-type"], body: body)
        func field(_ name: String) -> String? {
            upload.fields[name] ?? head.query.first(where: { $0.name == name })?.value
        }
        let format = field("response_format") ?? "json"
        guard format == "json" || format == "text" else {
            throw APIError(400, "unsupported response_format: " + String(format.prefix(256)))
        }
        guard let audio = upload.audio else { throw APIError(422, "Missing audio file") }
        guard !audio.isEmpty else { throw APIError(400, "Empty audio file") }
        let requested = field("language") ?? ""
        var selected = requested.isEmpty ? language : requested
        if selected == "detect" || selected == "autodetect" { selected = "auto" }
        guard (1...32).contains(selected.utf8.count), selected.utf8.allSatisfy({
            (97...122).contains($0) || $0 == 32 || $0 == 45
        }), selected.first?.isLetter == true else { throw APIError(400, "Unsupported language") }

        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("LocalSTT-API-" + UUID().uuidString)
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch { throw APIError(500, "Cannot create temporary audio file") }
        defer { try? fm.removeItem(at: directory) }
        let source = directory.appendingPathComponent("upload")
        let wav = directory.appendingPathComponent("audio.wav")
        do { try audio.write(to: source) }
        catch { throw APIError(500, "Cannot save upload") }

        let duration: Double
        do { duration = try convertAPIAudio(source, to: wav) }
        catch let error as APIError { throw error }
        catch { throw APIError(400, "Cannot decode audio file") }
        let began = ProcessInfo.processInfo.systemUptime
        let result = try recognize(wav, language: selected)
        let elapsed = ProcessInfo.processInfo.systemUptime - began
        let response: APIResponse
        if format == "text" {
            response = APIResponse(status: 200, contentType: "text/plain; charset=utf-8", body: Data(result.text.utf8))
        } else {
            var json = metadata
            if let type = result.fileType {
                json["compute_type"] = [1: "float16", 7: "q8_0", 8: "q5_0"][type] ?? "ggml_ftype_\(type)"
            }
            json["text"] = result.text
            json["language"] = result.language
            json["duration"] = duration
            json["processing_time"] = elapsed
            response = .json(200, json)
        }
        return Output(response: response, duration: duration, processing: elapsed)
    }

    private struct ResultFile: Decodable {
        struct Model: Decodable { let ftype: Int? }
        struct Language: Decodable { let language: String }
        struct Segment: Decodable { let text: String }
        let model: Model?
        let result: Language
        let transcription: [Segment]
    }

    private func recognize(_ wav: URL, language: String) throws -> (text: String, language: String, fileType: Int?) {
        let prefix = wav.deletingLastPathComponent().appendingPathComponent("transcript")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: cli)
        process.environment = LanguagePolicy.environment(allowedLanguages)
        process.arguments = ["-m", model, "-f", wav.path, "-l", language, "-oj", "-of", prefix.path,
                             "-bs", String(beam), "-t", String(threads)] + runtime
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() }
        catch { throw APIError(400, "Cannot start whisper-cli") }
        guard done.wait(timeout: .now() + 300) == .success else {
            if process.isRunning { process.terminate() }
            if done.wait(timeout: .now() + 2) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
            throw APIError(504, "Transcription timed out")
        }
        guard process.terminationStatus == 0 else { throw APIError(400, "Whisper decoding failed") }
        let url = prefix.appendingPathExtension("json")
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 8 * 1024 * 1024,
              let data = try? Data(contentsOf: url), let output = try? JSONDecoder().decode(ResultFile.self, from: data) else {
            throw APIError(400, "Cannot read Whisper result")
        }
        let text = output.transcription.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        return (text, output.result.language, output.model?.ftype)
    }
}

private func convertAPIAudio(_ source: URL, to destination: URL) throws -> Double {
    let badAudio = APIError(400, "Cannot decode audio file")
    let tooLong = APIError(413, "Decoded audio exceeds one hour")
    let input = try AVAudioFile(forReading: source)
    let format = input.processingFormat
    guard format.sampleRate.isFinite, (1...192_000).contains(format.sampleRate),
          (1...8).contains(format.channelCount) else { throw badAudio }
    let length = input.length
    guard length > 0 else { throw APIError(400, "Audio contains no samples") }
    guard Double(length) <= format.sampleRate * 3600 else { throw tooLong }

    guard let pcm = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
          let converter = AVAudioConverter(from: format, to: pcm),
          let converted = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 4096),
          let inputBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else { throw badAudio }
    converter.downmix = true
    let output = try AVAudioFile(forWriting: destination, settings: pcm.settings, commonFormat: .pcmFormatInt16, interleaved: true)
    defer { if #available(macOS 15, *) { output.close() } }
    return try convert()

    func convert() throws -> Double {
        nonisolated(unsafe) let samples = inputBuffer
        nonisolated(unsafe) var inputError: Error?
        var frames = 0
        while true {
            var error: NSError?
            let status = converter.convert(to: converted, error: &error) { requested, state in
                let count = min(Int64(requested), Int64(samples.frameCapacity), length - input.framePosition)
                guard count > 0 else {
                    state.pointee = .endOfStream
                    return nil
                }
                samples.frameLength = 0
                do { try input.read(into: samples, frameCount: AVAudioFrameCount(count)) }
                catch { inputError = error }
                guard inputError == nil, samples.frameLength > 0 else {
                    state.pointee = .endOfStream
                    return nil
                }
                state.pointee = .haveData
                return samples
            }
            guard inputError == nil, status != .error else { throw badAudio }
            frames += Int(converted.frameLength)
            guard frames <= 16_000 * 3600 else { throw tooLong }
            if converted.frameLength > 0 { try output.write(from: converted) }
            if status == .endOfStream { break }
            guard status == .haveData, converted.frameLength > 0 else { throw badAudio }
        }
        guard frames > 0 else { throw APIError(400, "Audio contains no samples") }
        return Double(frames) / 16_000
    }
}
