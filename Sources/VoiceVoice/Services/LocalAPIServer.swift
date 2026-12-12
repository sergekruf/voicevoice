import Foundation
import Network

/// Локальный OpenAI-совместимый HTTP-сервер (`POST /v1/audio/transcriptions`,
/// `POST /audio/transcriptions`, `GET /health`) строго на loopback `127.0.0.1`.
/// Позволяет внешним приложениям (например, Orca в режиме OpenAI-compatible)
/// использовать уже загруженную в VoiceVoice модель GigaAM + пунктуацию + актуальный
/// словарь правок без дублирования модели в памяти и без отдельных сервисов.
final class LocalAPIServer {
    static let shared = LocalAPIServer()
    static let defaultPort: UInt16 = 18765

    private static let maxHeaderBytes = 64 * 1024
    private static let maxBodyBytes = 100 * 1024 * 1024
    private static let readTimeoutSeconds: TimeInterval = 30

    private let queue = DispatchQueue(label: "voicevoice.localapi", qos: .userInitiated)
    private var listener: NWListener?
    private var activeSessions: [ObjectIdentifier: ConnectionSession] = [:]
    private(set) var boundPort: UInt16 = defaultPort

    private init() {}

    /// Порт с учётом переменной окружения `VOICEVOICE_API_PORT` и настроек приложения.
    static func configuredPort() -> UInt16 {
        if let raw = ProcessInfo.processInfo.environment["VOICEVOICE_API_PORT"],
           let p = UInt16(raw), p > 0 {
            return p
        }
        let stored = AppSettings.shared.localAPIPort
        if stored > 0 && stored <= Int(UInt16.max) {
            return UInt16(stored)
        }
        return defaultPort
    }

    /// Запустить слушатель на `127.0.0.1:<port>`. Идемпотентно.
    func start(port: UInt16? = nil, onReady: ((Result<UInt16, Error>) -> Void)? = nil) {
        let targetPort = port ?? Self.configuredPort()
        queue.async { [weak self] in
            guard let self else { return }
            if self.listener != nil {
                onReady?(.success(self.boundPort))
                return
            }
            guard let nwPort = NWEndpoint.Port(rawValue: targetPort) else {
                let err = NSError(domain: "LocalAPIServer", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "Invalid port \(targetPort)"])
                DebugLog.log("LocalAPI: invalid port \(targetPort)")
                onReady?(.failure(err))
                return
            }

            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)

            do {
                let listener = try NWListener(using: params)
                var readyCallback = onReady
                listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        let actual = listener.port?.rawValue ?? targetPort
                        self.boundPort = actual
                        DebugLog.log("LocalAPI: listening on http://127.0.0.1:\(actual)/v1/audio/transcriptions")
                        readyCallback?(.success(actual))
                        readyCallback = nil
                    case .failed(let error):
                        DebugLog.log("LocalAPI: listener failed on 127.0.0.1:\(targetPort) — \(error)")
                        listener.cancel()
                        if self.listener === listener { self.listener = nil }
                        readyCallback?(.failure(error))
                        readyCallback = nil
                    case .cancelled:
                        if self.listener === listener { self.listener = nil }
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] conn in
                    self?.handleConnection(conn)
                }
                self.listener = listener
                self.boundPort = targetPort
                listener.start(queue: self.queue)
            } catch {
                DebugLog.log("LocalAPI: failed to create listener on 127.0.0.1:\(targetPort) — \(error)")
                onReady?(.failure(error))
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            let sessions = self.activeSessions.values
            self.activeSessions.removeAll()
            for s in sessions { s.forceClose() }
            guard let listener = self.listener else { return }
            self.listener = nil
            listener.cancel()
            DebugLog.log("LocalAPI: stopped")
        }
    }

    // MARK: - Connection handling

    private func handleConnection(_ connection: NWConnection) {
        let session = ConnectionSession(connection: connection, queue: queue, port: boundPort) { [weak self] id in
            self?.activeSessions.removeValue(forKey: id)
        }
        activeSessions[ObjectIdentifier(session)] = session
        session.start()
    }
}

// MARK: - Per-connection HTTP/1.1 reader & router

private final class ConnectionSession: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let port: UInt16
    private let onClose: (ObjectIdentifier) -> Void

    private var buffer = Data()
    private var parsedHead: HTTPRequestHead?
    private var sentContinue = false
    private var finished = false
    private var closedNotified = false
    private var timeoutWork: DispatchWorkItem?

    init(connection: NWConnection, queue: DispatchQueue, port: UInt16, onClose: @escaping (ObjectIdentifier) -> Void) {
        self.connection = connection
        self.queue = queue
        self.port = port
        self.onClose = onClose
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled:
                self.cancelTimeout()
                self.finished = true
                self.notifyClosed()
            default:
                break
            }
        }
        connection.start(queue: queue)
        armTimeout()
        receiveNext()
    }

    func forceClose() {
        close()
    }

    private func notifyClosed() {
        guard !closedNotified else { return }
        closedNotified = true
        onClose(ObjectIdentifier(self))
    }

    private func armTimeout() {
        timeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.close()
        }
        timeoutWork = work
        queue.asyncAfter(deadline: .now() + 30, execute: work)
    }

    private func cancelTimeout() {
        timeoutWork?.cancel()
        timeoutWork = nil
    }

    private func receiveNext() {
        guard !finished else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, !self.finished else { return }
            if let error {
                DebugLog.log("LocalAPI: receive error — \(error)")
                self.close()
                return
            }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.armTimeout()
            }
            self.processBuffer(eof: isComplete)
        }
    }

    private func processBuffer(eof: Bool) {
        if parsedHead == nil {
            let headerSeparator = Data([13, 10, 13, 10]) // \r\n\r\n
            if let range = buffer.range(of: headerSeparator) {
                let headerData = buffer.subdata(in: 0..<range.lowerBound)
                buffer.removeSubrange(0..<range.upperBound)
                do {
                    let head = try HTTPParser.parseHead(headerData)
                    if let contentLength = head.contentLength, contentLength > 100 * 1024 * 1024 {
                        send(.jsonError(status: 413, reason: "Payload Too Large", message: "Request body too large"))
                        return
                    }
                    self.parsedHead = head
                    if !sentContinue, head.headers["expect"]?.lowercased().contains("100-continue") == true {
                        sentContinue = true
                        let cont = Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)
                        connection.send(content: cont, completion: .contentProcessed { _ in })
                    }
                } catch {
                    send(.jsonError(status: 400, reason: "Bad Request", message: error.localizedDescription))
                    return
                }
            } else {
                if buffer.count > 64 * 1024 {
                    send(.jsonError(status: 431, reason: "Request Header Fields Too Large", message: "Headers too large"))
                    return
                }
                if eof {
                    close()
                    return
                }
                receiveNext()
                return
            }
        }

        guard let head = parsedHead else { return }

        if head.isChunked {
            do {
                if let body = try HTTPParser.decodeChunkedBody(buffer, maxBytes: 100 * 1024 * 1024) {
                    cancelTimeout()
                    dispatch(HTTPRequest(head: head, body: body))
                    return
                }
            } catch {
                send(.jsonError(status: 400, reason: "Bad Request", message: error.localizedDescription))
                return
            }
            if eof {
                send(.jsonError(status: 400, reason: "Bad Request", message: "Incomplete chunked request body"))
                return
            }
            receiveNext()
            return
        }

        if let expected = head.contentLength {
            if buffer.count >= expected {
                let body = buffer.prefix(expected)
                cancelTimeout()
                dispatch(HTTPRequest(head: head, body: Data(body)))
                return
            }
            if eof {
                send(.jsonError(status: 400, reason: "Bad Request", message: "Incomplete request body"))
                return
            }
            receiveNext()
            return
        }

        // Neither Content-Length nor Transfer-Encoding: chunked → empty body.
        cancelTimeout()
        dispatch(HTTPRequest(head: head, body: Data()))
    }

    private func dispatch(_ request: HTTPRequest) {
        let port = self.port
        let queue = self.queue
        Task {
            let response = await LocalAPIRouter.handle(request, port: port)
            queue.async {
                self.send(response)
            }
        }
    }

    private func send(_ response: HTTPResponse) {
        guard !finished else { return }
        finished = true
        cancelTimeout()
        let raw = response.serialize()
        connection.send(content: raw, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.connection.cancel()
            self.notifyClosed()
        })
    }

    private func close() {
        guard !finished else {
            notifyClosed()
            return
        }
        finished = true
        cancelTimeout()
        connection.cancel()
        notifyClosed()
    }
}

// MARK: - Router

private enum LocalAPIRouter {
    static func handle(_ request: HTTPRequest, port: UInt16) async -> HTTPResponse {
        let method = request.head.method
        let path = request.head.normalizedPath

        switch path {
        case "/health":
            if method == "OPTIONS" { return .noContent() }
            guard method == "GET" else {
                return .jsonError(status: 405, reason: "Method Not Allowed", message: "Method not allowed")
            }
            let payload = await MainActor.run {
                AppController.shared.localAPIHealthPayload(port: port)
            }
            return .json(status: 200, reason: "OK", object: payload)

        case "/v1/audio/transcriptions", "/audio/transcriptions":
            if method == "OPTIONS" { return .noContent() }
            guard method == "POST" else {
                return .jsonError(status: 405, reason: "Method Not Allowed", message: "Method not allowed")
            }
            return await handleTranscription(request)

        default:
            return .jsonError(status: 404, reason: "Not Found", message: "Not found")
        }
    }

    private static func handleTranscription(_ request: HTTPRequest) async -> HTTPResponse {
        guard let contentType = request.head.headers["content-type"],
              let boundary = HTTPParser.extractBoundary(from: contentType) else {
            return .jsonError(status: 400, reason: "Bad Request", message: "Missing audio file")
        }

        let parts = HTTPParser.parseMultipart(body: request.body, boundary: boundary)
        guard let filePart = parts.first(where: { $0.name == "file" }),
              !filePart.data.isEmpty else {
            return .jsonError(status: 400, reason: "Bad Request", message: "Missing audio file")
        }

        let requestedModel = parts.first(where: { $0.name == "model" }).flatMap(\.stringValue)
        let requestedLanguage = parts.first(where: { $0.name == "language" }).flatMap(\.stringValue)
        let responseFormat = (parts.first(where: { $0.name == "response_format" }).flatMap(\.stringValue) ?? "json")
            .lowercased()

        // Сохраняем загруженный файл во временный файл и декодируем через общий AudioFileDecoder
        // (быстрый нативный AVAudioFile для WAV/PCM + фоллбэк на afconvert/ffmpeg).
        let ext = sanitizedExtension(from: filePart.filename) ?? "wav"
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicevoice-api-\(UUID().uuidString).\(ext)")

        let samples: [Float]
        do {
            samples = try await Task.detached(priority: .userInitiated) {
                defer { try? FileManager.default.removeItem(at: tempURL) }
                try filePart.data.write(to: tempURL, options: .atomic)
                return try AudioFileDecoder.decode(url: tempURL)
            }.value
        } catch {
            DebugLog.log("LocalAPI: decode failed (bytes=\(filePart.data.count), file=\(filePart.filename ?? "-")) — \(error.localizedDescription)")
            return .jsonError(status: 400, reason: "Bad Request", message: "Failed to decode audio: \(error.localizedDescription)")
        }

        do {
            let result = try await AppController.shared.transcribeForLocalAPI(samples)
            let duration = Double(samples.count) / AudioRecorder.targetSampleRate
            DebugLog.log(
                "LocalAPI: POST \(request.head.normalizedPath) model=\(requestedModel ?? "-") lang=\(requestedLanguage ?? "-") "
                    + "audio=\(String(format: "%.2f", duration))s engine=\(result.engine.rawValue) "
                    + "ms=\(result.processingMs) chars=\(result.text.count)"
            )
            switch responseFormat {
            case "text":
                return HTTPResponse(
                    status: 200,
                    reason: "OK",
                    contentType: "text/plain; charset=utf-8",
                    body: Data(result.text.utf8)
                )
            case "verbose_json":
                return .json(status: 200, reason: "OK", object: [
                    "text": result.text,
                    "duration": (duration * 100).rounded() / 100,
                    "model": result.modelId,
                    "processing_ms": result.processingMs,
                ])
            default:
                return .json(status: 200, reason: "OK", object: ["text": result.text])
            }
        } catch {
            DebugLog.log("LocalAPI: transcription failed — \(error.localizedDescription)")
            return .jsonError(status: 500, reason: "Internal Server Error", message: error.localizedDescription)
        }
    }

    private static func sanitizedExtension(from filename: String?) -> String? {
        guard let filename, !filename.isEmpty else { return nil }
        let ext = (filename as NSString).pathExtension.lowercased()
        guard !ext.isEmpty, ext.count <= 10,
              ext.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) && $0.isASCII }) else {
            return nil
        }
        return ext
    }
}

// MARK: - HTTP & Multipart primitives

private struct HTTPRequestHead {
    let method: String
    let target: String
    let normalizedPath: String
    let headers: [String: String]
    let contentLength: Int?
    let isChunked: Bool
}

private struct HTTPRequest {
    let head: HTTPRequestHead
    let body: Data
}

private struct MultipartPart {
    let name: String
    let filename: String?
    let contentType: String?
    let data: Data

    var stringValue: String? {
        String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct HTTPResponse {
    let status: Int
    let reason: String
    let contentType: String?
    let body: Data

    static func noContent() -> HTTPResponse {
        HTTPResponse(status: 204, reason: "No Content", contentType: nil, body: Data())
    }

    static func json(status: Int, reason: String, object: [String: Any]) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]))
            ?? Data("{}".utf8)
        return HTTPResponse(status: status, reason: reason, contentType: "application/json; charset=utf-8", body: data)
    }

    static func jsonError(status: Int, reason: String, message: String) -> HTTPResponse {
        json(status: status, reason: reason, object: ["error": ["message": message]])
    }

    func serialize() -> Data {
        var header = "HTTP/1.1 \(status) \(reason)\r\n"
        if let contentType {
            header += "Content-Type: \(contentType)\r\n"
        }
        header += "Content-Length: \(body.count)\r\n"
        header += "Connection: close\r\n"
        header += "\r\n"
        var out = Data(header.utf8)
        out.append(body)
        return out
    }
}

private enum HTTPParser {
    struct ParseError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func parseHead(_ data: Data) throws -> HTTPRequestHead {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw ParseError(message: "Malformed HTTP headers")
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            throw ParseError(message: "Empty HTTP request line")
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            throw ParseError(message: "Invalid HTTP request line")
        }
        let method = parts[0].uppercased()
        let target = String(parts[1])
        var path = String(target.split(separator: "?", maxSplits: 1).first ?? "")
        if path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let existing = headers[key] {
                headers[key] = existing + ", " + val
            } else {
                headers[key] = val
            }
        }

        var contentLength: Int?
        if let rawCL = headers["content-length"] {
            guard let parsed = Int(rawCL), parsed >= 0 else {
                throw ParseError(message: "Invalid Content-Length")
            }
            contentLength = parsed
        }
        let isChunked = headers["transfer-encoding"]?.lowercased().contains("chunked") == true
        return HTTPRequestHead(
            method: method,
            target: target,
            normalizedPath: path,
            headers: headers,
            contentLength: contentLength,
            isChunked: isChunked
        )
    }

    /// Декодирует HTTP/1.1 `Transfer-Encoding: chunked`. Возвращает `nil`, если тело ещё не дочитано.
    static func decodeChunkedBody(_ raw: Data, maxBytes: Int) throws -> Data? {
        let crlf = Data([13, 10])
        var pos = raw.startIndex
        var decoded = Data()

        while true {
            guard let lineEnd = raw.range(of: crlf, options: [], in: pos..<raw.endIndex) else {
                return nil
            }
            let sizeLineData = raw[pos..<lineEnd.lowerBound]
            guard let sizeLine = String(data: sizeLineData, encoding: .ascii) else {
                throw ParseError(message: "Invalid chunk size line")
            }
            let hexPart = sizeLine.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkSize = Int(hexPart, radix: 16), chunkSize >= 0 else {
                throw ParseError(message: "Invalid chunk size")
            }
            pos = lineEnd.upperBound

            if chunkSize == 0 {
                // Конец потока: пустая строка `\r\n` или трейлеры, завершающиеся `\r\n\r\n`.
                let remaining = raw.endIndex - pos
                if remaining >= 2, raw[pos] == 13, raw[pos + 1] == 10 {
                    return decoded
                }
                let trailerEnd = Data([13, 10, 13, 10])
                if raw.range(of: trailerEnd, options: [], in: pos..<raw.endIndex) != nil {
                    return decoded
                }
                return nil
            }

            if decoded.count + chunkSize > maxBytes {
                throw ParseError(message: "Chunked body too large")
            }
            guard pos + chunkSize + 2 <= raw.endIndex else {
                return nil
            }
            decoded.append(raw[pos..<(pos + chunkSize)])
            pos += chunkSize
            guard raw[pos] == 13 && raw[pos + 1] == 10 else {
                throw ParseError(message: "Missing CRLF after chunk payload")
            }
            pos += 2
        }
    }

    static func extractBoundary(from contentType: String) -> String? {
        let segments = contentType.split(separator: ";")
        guard let first = segments.first,
              first.trimmingCharacters(in: .whitespaces).lowercased() == "multipart/form-data" else {
            return nil
        }
        for segment in segments.dropFirst() {
            let trimmed = segment.trimmingCharacters(in: .whitespaces)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            guard key == "boundary" else { continue }
            var val = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if val.hasPrefix("\"") && val.hasSuffix("\"") && val.count >= 2 {
                val = String(val.dropFirst().dropLast())
            }
            return val.isEmpty ? nil : val
        }
        return nil
    }

    static func parseMultipart(body: Data, boundary: String) -> [MultipartPart] {
        let delimiter = Data("--\(boundary)".utf8)
        let crlf2 = Data([13, 10, 13, 10])
        let lf2 = Data([10, 10])
        var parts: [MultipartPart] = []

        guard var cursor = body.range(of: delimiter)?.upperBound else {
            return []
        }

        while cursor < body.endIndex {
            // Закрывающий маркер `--boundary--`.
            if cursor + 1 < body.endIndex, body[cursor] == 45, body[cursor + 1] == 45 {
                break
            }
            if cursor + 1 < body.endIndex, body[cursor] == 13, body[cursor + 1] == 10 {
                cursor += 2
            } else if body[cursor] == 10 {
                cursor += 1
            } else {
                break
            }

            guard let nextDelimiter = body.range(of: delimiter, options: [], in: cursor..<body.endIndex) else {
                break
            }
            var partEnd = nextDelimiter.lowerBound
            // По RFC 2046 перевод строки непосредственно перед `--boundary` относится к разделителю.
            if partEnd >= cursor + 2, body[partEnd - 2] == 13, body[partEnd - 1] == 10 {
                partEnd -= 2
            } else if partEnd >= cursor + 1, body[partEnd - 1] == 10 {
                partEnd -= 1
            }

            let partSlice = body[cursor..<partEnd]
            let headerSplit = partSlice.range(of: crlf2) ?? partSlice.range(of: lf2)
            if let split = headerSplit {
                let rawHeaders = partSlice[partSlice.startIndex..<split.lowerBound]
                let payload = Data(partSlice[split.upperBound..<partSlice.endIndex])
                if let headerStr = String(data: rawHeaders, encoding: .utf8)
                    ?? String(data: rawHeaders, encoding: .isoLatin1),
                   let part = buildPart(headersText: headerStr, payload: payload) {
                    parts.append(part)
                }
            }

            cursor = nextDelimiter.upperBound
        }

        return parts
    }

    private static func buildPart(headersText: String, payload: Data) -> MultipartPart? {
        let lines = headersText.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n")
        var disposition: String?
        var contentType: String?
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if key == "content-disposition" { disposition = val }
            if key == "content-type" { contentType = val }
        }
        guard let disposition, let name = extractDispositionParam("name", from: disposition) else {
            return nil
        }
        let filename = extractDispositionParam("filename", from: disposition)
        return MultipartPart(name: name, filename: filename, contentType: contentType, data: payload)
    }

    private static func extractDispositionParam(_ param: String, from header: String) -> String? {
        for segment in header.split(separator: ";").dropFirst() {
            let trimmed = segment.trimmingCharacters(in: .whitespaces)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            guard key == param else { continue }
            var val = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if val.hasPrefix("\"") && val.hasSuffix("\"") && val.count >= 2 {
                val = String(val.dropFirst().dropLast())
            }
            return val
        }
        return nil
    }
}
