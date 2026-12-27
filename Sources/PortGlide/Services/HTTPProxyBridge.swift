import Foundation
import Network

/// Track one HTTP request's body boundary. Never relay a second request to the first target.
struct HTTPRequestBody: Equatable {
    enum Phase: Equatable { case fixed(Int), size, chunk(Int), chunkCR, chunkLF, trailer, done }
    private var phase: Phase
    private var line = [UInt8]()
    private var trailerBytes = 0

    init(length: Int) { phase = .fixed(length) }
    init(chunked: Void) { phase = .size }
    var complete: Bool { phase == .fixed(0) || phase == .done }

    mutating func consume(_ bytes: Data) throws {
        var index = bytes.startIndex
        while index < bytes.endIndex {
            switch phase {
            case let .fixed(remaining):
                let size = bytes.distance(from: index, to: bytes.endIndex)
                guard size <= remaining else { throw Self.invalid }
                phase = .fixed(remaining - size)
                return
            case let .chunk(remaining):
                let count = min(remaining, bytes.distance(from: index, to: bytes.endIndex))
                index = bytes.index(index, offsetBy: count)
                phase = count == remaining ? .chunkCR : .chunk(remaining - count)
                continue
            case .chunkCR:
                guard bytes[index] == 13 else { throw Self.invalid }
                phase = .chunkLF
            case .chunkLF:
                guard bytes[index] == 10 else { throw Self.invalid }
                phase = .size
            case .size, .trailer:
                let byte = bytes[index]
                guard byte == 13 || byte == 10 || (32...126).contains(byte), line.count < 8192 else { throw Self.invalid }
                line.append(byte)
                if byte == 10 {
                    guard line.count >= 2, line[line.count - 2] == 13,
                          !line.dropLast(2).contains(13) else { throw Self.invalid }
                    let text = String(decoding: line.dropLast(2), as: UTF8.self)
                    line.removeAll(keepingCapacity: true)
                    if phase == .size {
                        let size = text.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
                        guard !size.isEmpty, size.utf8.count <= 16,
                              size.allSatisfy({ $0.isASCII && $0.isHexDigit }), let count = Int(size, radix: 16) else { throw Self.invalid }
                        phase = count == 0 ? .trailer : .chunk(count)
                    } else if text.isEmpty { phase = .done }
                    else {
                        trailerBytes += text.utf8.count + 2
                        guard trailerBytes <= 16_384, let colon = text.firstIndex(of: ":") else { throw Self.invalid }
                        let name = text[..<colon].lowercased()
                        guard HTTPProxyRequest.validToken(name), !["host", "content-length", "transfer-encoding", "connection", "proxy-authorization"].contains(name) else { throw Self.invalid }
                    }
                }
            case .done: throw Self.invalid
            }
            index = bytes.index(after: index)
        }
    }

    private static let invalid = HTTPProxyBridgeError.invalidRequest("Некорректная граница тела HTTP-запроса.")
}

struct HTTPProxyRequest: Equatable {
    let targetHost: String
    let targetPort: Int
    let isConnect: Bool
    let upstreamPayload: Data?
    let body: HTTPRequestBody?

    static func validToken(_ token: String) -> Bool {
        !token.isEmpty && token.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                || "!#$%&'*+-.^_`|~".utf8.contains(byte)
        }
    }

    static func parse(_ data: Data) throws -> HTTPProxyRequest {
        guard let headerRange = data.range(of: Data("\r\n\r\n".utf8)) else { throw HTTPProxyBridgeError.incompleteRequest }
        let early = Data(data[headerRange.upperBound...])
        guard let header = String(data: data[..<headerRange.lowerBound], encoding: .utf8) else { throw invalid }
        let lines = header.components(separatedBy: "\r\n")
        let requestParts = (lines.first ?? "").split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard requestParts.count == 3, validToken(requestParts[0]), !requestParts[1].isEmpty,
              ["HTTP/1.0", "HTTP/1.1"].contains(requestParts[2]),
              requestParts[1].utf8.allSatisfy({ (33...126).contains($0) }) else { throw invalid }

        var headers = [(name: String, value: String)]()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw invalid }
            let name = String(line[..<colon]).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard validToken(name), value.utf8.allSatisfy({ $0 == 9 || ($0 >= 32 && $0 != 127) }) else { throw invalid }
            headers.append((name, value))
        }
        func values(_ name: String) -> [String] { headers.filter { $0.name == name }.map(\.value) }
        let hostHeaders = values("host")
        let lengths = values("content-length")
        let encodings = values("transfer-encoding")
        guard hostHeaders.count <= 1, lengths.count <= 1, encodings.count <= 1,
              lengths.isEmpty || encodings.isEmpty else { throw invalid }
        let length: Int
        if let text = lengths.first {
            guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }), let count = Int(text) else { throw invalid }
            length = count
        } else { length = 0 }
        if requestParts[0].uppercased() == "CONNECT" {
            let target = try parseAuthority(requestParts[1], defaultPort: 443)
            guard length == 0, encodings.isEmpty else { throw invalid }
            if let host = hostHeaders.first {
                guard sameTarget(try parseAuthority(host, defaultPort: 443), target) else { throw invalid }
            }
            return HTTPProxyRequest(targetHost: target.host, targetPort: target.port, isConnect: true,
                                    upstreamPayload: early.isEmpty ? nil : early, body: nil)
        }

        let target: (host: String, port: Int)
        let requestTarget: String
        if let url = URLComponents(string: requestParts[1]), let rawHost = url.host {
            guard url.scheme?.lowercased() == "http", url.user == nil, url.password == nil, url.fragment == nil else { throw invalid }
            let host = rawHost.hasPrefix("[") && rawHost.hasSuffix("]") ? String(rawHost.dropFirst().dropLast()) : rawHost
            target = try validate(host: host, port: url.port ?? 80)
            let path = url.percentEncodedPath.isEmpty ? "/" : url.percentEncodedPath
            requestTarget = url.percentEncodedQuery.map { "\(path)?\($0)" } ?? path
        } else {
            guard requestParts[1].hasPrefix("/"), !requestParts[1].hasPrefix("//"), let authority = hostHeaders.first else { throw invalid }
            target = try parseAuthority(authority, defaultPort: 80)
            requestTarget = requestParts[1]
        }
        if let host = hostHeaders.first {
            guard sameTarget(try parseAuthority(host, defaultPort: 80), target) else { throw invalid }
        }
        let connectionFields = values("connection").flatMap { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() } }
        guard connectionFields.allSatisfy(validToken), !connectionFields.contains(where: { ["host", "content-length", "transfer-encoding", "upgrade"].contains($0) }),
              values("upgrade").isEmpty else { throw invalid }
        var body: HTTPRequestBody
        if let encoding = encodings.first {
            guard encoding.lowercased() == "chunked" else { throw invalid }
            body = HTTPRequestBody(chunked: ())
        } else { body = HTTPRequestBody(length: length) }
        try body.consume(early)
        let authority = target.host.contains(":") ? "[\(target.host)]" : target.host
        let host = target.port == 80 ? authority : "\(authority):\(target.port)"
        var outgoing = ["\(requestParts[0]) \(requestTarget) \(requestParts[2])", "Host: \(host)", "Connection: close"]
        for (name, value) in headers where !["host", "connection", "proxy-connection", "proxy-authorization"].contains(name) && !connectionFields.contains(name) {
            outgoing.append("\(name): \(value)")
        }
        var payload = Data((outgoing.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        payload.append(early)
        return HTTPProxyRequest(targetHost: target.host, targetPort: target.port, isConnect: false,
                                upstreamPayload: payload, body: body)
    }

    private static func sameTarget(_ left: (host: String, port: Int), _ right: (host: String, port: Int)) -> Bool {
        func normalize(_ host: String) -> String {
            if let ip = IPv6Address(host) { return String(describing: ip) }
            return host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }
        return left.port == right.port && normalize(left.host) == normalize(right.host)
    }

    private static func parseAuthority(_ authority: String, defaultPort: Int) throws -> (host: String, port: Int) {
        if authority.hasPrefix("[") {
            guard let closing = authority.firstIndex(of: "]") else { throw invalid }
            let host = String(authority[authority.index(after: authority.startIndex)..<closing])
            guard IPv6Address(host) != nil else { throw invalid }
            let suffix = authority[authority.index(after: closing)...]
            if suffix.isEmpty { return try validate(host: host, port: defaultPort) }
            guard suffix.first == ":", let port = Int(suffix.dropFirst()) else { throw invalid }
            return try validate(host: host, port: port)
        }
        let parts = authority.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first, let port = parts.count == 2 ? Int(parts[1]) : defaultPort else { throw invalid }
        return try validate(host: String(first), port: port)
    }

    private static func validate(host: String, port: Int) throws -> (host: String, port: Int) {
        guard ServerProfile.isTargetHost(host), (1...65535).contains(port) else { throw invalid }
        return (host, port)
    }

    private static let invalid = HTTPProxyBridgeError.invalidRequest("Некорректный HTTP-запрос.")
}

enum SOCKS5Protocol {
    static let greeting = Data([0x05, 0x01, 0x00])

    static func connectRequest(host: String, port: Int) throws -> Data {
        let hostBytes = Array(host.utf8)
        guard !hostBytes.isEmpty, hostBytes.count <= 255, (1...65535).contains(port) else {
            throw HTTPProxyBridgeError.invalidRequest("Некорректный SOCKS5 target.")
        }
        return Data([0x05, 0x01, 0x00, 0x03, UInt8(hostBytes.count)]
            + hostBytes
            + [UInt8(port >> 8), UInt8(port & 0xff)])
    }
}

enum HTTPProxyBridgeError: LocalizedError, Equatable {
    case incompleteRequest
    case invalidRequest(String)
    case listener(String)
    case socks(String)

    var errorDescription: String? {
        switch self {
        case .incompleteRequest:
            return "Получен неполный HTTP-запрос."
        case let .invalidRequest(message), let .listener(message), let .socks(message):
            return message
        }
    }
}

enum ProxyMode {
    case http
    case whatsApp(WhatsAppChannel, verifyTunnel: @MainActor @Sendable () async -> Bool)
}

typealias ProxyUpstreamVerifier = @MainActor @Sendable (Int) async -> Bool
typealias ProxyPeerAuthorizer = @MainActor @Sendable (NWEndpoint, Int) async -> Bool

final class LocalProxyBridge {
    private let mode: ProxyMode
    private let verifyUpstream: ProxyUpstreamVerifier
    private let authorizePeer: ProxyPeerAuthorizer
    private let sessionLimit: Int
    private let handshakeTimeout: TimeInterval

    init(mode: ProxyMode = .http, verifyUpstream: @escaping ProxyUpstreamVerifier,
         authorizePeer: @escaping ProxyPeerAuthorizer = { await LocalPeerAccess.shared.authorize($0, listenerPort: $1) },
         sessionLimit: Int = 128, handshakeTimeout: TimeInterval = 60) {
        self.mode = mode
        self.verifyUpstream = verifyUpstream
        self.authorizePeer = authorizePeer
        self.sessionLimit = sessionLimit
        self.handshakeTimeout = handshakeTimeout
    }

    private let queue = DispatchQueue(label: "io.portglide.local-proxy")
    private let lock = NSLock()
    private var listener: NWListener?
    private var ready = false
    private var sessions: [UUID: ProxyClientSession] = [:]
    private(set) var listenPort: Int?
    private(set) var socksPort: Int?

    var isRunning: Bool {
        locked { listener != nil }
    }

    func start(listenPort: Int, socksPort: Int) async throws {
        let matchesCurrentPorts = locked {
            self.ready && self.listener != nil && self.listenPort == listenPort && self.socksPort == socksPort
        }
        if matchesCurrentPorts {
            return
        }
        stop()

        guard let rawPort = UInt16(exactly: listenPort),
              let port = NWEndpoint.Port(rawValue: rawPort) else {
            throw HTTPProxyBridgeError.listener("Некорректный порт прокси: \(listenPort).")
        }
        let parameters = NWParameters.tcp
        if case .whatsApp = mode {
            // Established sockets can linger in TIME_WAIT across an app restart.
            // TunnelController checks for live listeners separately before binding.
            parameters.allowLocalEndpointReuse = true
        }
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw HTTPProxyBridgeError.listener("Не удалось создать локальный прокси: \(error.localizedDescription)")
        }

        locked {
            self.listener = listener
            self.ready = false
            self.listenPort = listenPort
            self.socksPort = socksPort
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            guard let self, let listener else { connection.cancel(); return }
            self.accept(connection, listener: listener, listenPort: listenPort, socksPort: socksPort)
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let gate = CallbackGate()
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                switch state {
                case .ready:
                    if let self, let listener { self.locked { if self.listener === listener { self.ready = true } } }
                    gate.runOnce { continuation.resume() }
                case let .failed(error), let .waiting(error):
                    if let listener { self?.stop(only: listener) }
                    gate.runOnce {
                        continuation.resume(throwing: HTTPProxyBridgeError.listener(
                            "Не удалось открыть 127.0.0.1:\(listenPort): \(error.localizedDescription)"
                        ))
                    }
                case .cancelled:
                    gate.runOnce {
                        continuation.resume(throwing: HTTPProxyBridgeError.listener("Запуск прокси отменён."))
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { stop(only: nil) }

    private func stop(only expected: NWListener?) {
        let resources = locked { () -> (NWListener?, [ProxyClientSession]) in
            if let expected, listener !== expected { return (nil, []) }
            let resources = (listener, Array(sessions.values))
            listener = nil
            ready = false
            listenPort = nil
            socksPort = nil
            sessions.removeAll()
            return resources
        }
        resources.0?.cancel()
        resources.1.forEach { $0.cancel() }
    }

    func invalidateSessions() {
        locked { Array(sessions.values) }.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection, listener: NWListener, listenPort: Int, socksPort: Int) {
        let id = UUID()
        let session = ProxyClientSession(
            client: connection,
            mode: mode,
            socksPort: socksPort, listenPort: listenPort,
            authorizePeer: authorizePeer, verifyUpstream: verifyUpstream, handshakeTimeout: handshakeTimeout,
            queue: queue
        ) { [weak self] in
            self?.locked { self?.sessions.removeValue(forKey: id) }
        }
        let accepted = locked { () -> Bool in
            guard self.listener === listener, sessions.count < sessionLimit else { return false }
            sessions[id] = session
            return true
        }
        guard accepted else {
            connection.cancel()
            return
        }
        session.start()
    }

    @discardableResult
    private func locked<T>(_ action: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return action()
    }
}

private final class CallbackGate: @unchecked Sendable {
    private let lock = NSLock()
    private var hasRun = false

    func runOnce(_ action: () -> Void) {
        lock.lock()
        guard !hasRun else {
            lock.unlock()
            return
        }
        hasRun = true
        lock.unlock()
        action()
    }
}

// All mutable session state is confined to the listener's serial queue.
private final class ProxyClientSession: @unchecked Sendable {
    private let client: NWConnection
    private let mode: ProxyMode
    private var httpRequest: HTTPProxyRequest?
    private let socksPort: Int
    private let listenPort: Int
    private let authorizePeer: ProxyPeerAuthorizer
    private let verifyUpstream: ProxyUpstreamVerifier
    private let handshakeTimeout: TimeInterval
    private let queue: DispatchQueue
    private let onClose: () -> Void
    private var upstream: NWConnection?
    private var requestBuffer = Data()
    private var closed = false
    private var handshakeComplete = false
    private var authorizationStarted = false

    init(
        client: NWConnection,
        mode: ProxyMode,
        socksPort: Int, listenPort: Int,
        authorizePeer: @escaping ProxyPeerAuthorizer, verifyUpstream: @escaping ProxyUpstreamVerifier,
        handshakeTimeout: TimeInterval,
        queue: DispatchQueue,
        onClose: @escaping () -> Void
    ) {
        self.client = client
        self.mode = mode
        self.socksPort = socksPort
        self.listenPort = listenPort
        self.authorizePeer = authorizePeer
        self.verifyUpstream = verifyUpstream
        self.handshakeTimeout = handshakeTimeout
        self.queue = queue
        self.onClose = onClose
    }

    func start() {
        queue.asyncAfter(deadline: .now() + handshakeTimeout) { [weak self] in
            guard let self, !handshakeComplete else { return }
            close()
        }
        client.stateUpdateHandler = { [weak self] state in
            guard let self, !closed else { return }
            switch state {
            case .ready where !authorizationStarted:
                authorizationStarted = true
                Task { [weak self] in
                    guard let self else { return }
                    let allowed = await self.authorizePeer(self.client.endpoint, self.listenPort)
                    self.queue.async { [weak self] in
                        guard let self, !closed else { return }
                        guard allowed else { close(); return }
                        beginRequest()
                    }
                }
            case .failed, .cancelled: close()
            default: break
            }
        }
        client.start(queue: queue)
    }

    private func beginRequest() {
        switch mode {
        case .http: receiveRequest()
        case let .whatsApp(channel, _):
            do { try connectUpstream(host: channel.host, port: channel.destinationPort) }
            catch { close() }
        }
    }

    func cancel() {
        queue.async { self.close() }
    }

    private func receiveRequest() {
        client.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, complete, error in
            guard let self, !closed else { return }
            if let data {
                requestBuffer.append(data)
            }
            if requestBuffer.count > 65_536 {
                sendClientError(status: 431, reason: "Request Header Fields Too Large")
                return
            }
            if requestBuffer.range(of: Data("\r\n\r\n".utf8)) != nil {
                do {
                    let request = try HTTPProxyRequest.parse(requestBuffer)
                    httpRequest = request
                    try connectUpstream(host: request.targetHost, port: request.targetPort)
                } catch {
                    sendClientError(status: 400, reason: "Bad Request")
                }
                return
            }
            if complete || error != nil {
                close()
            } else {
                receiveRequest()
            }
        }
    }

    private func connectUpstream(host: String, port targetPort: Int) throws {
        guard let rawPort = UInt16(exactly: socksPort),
              let port = NWEndpoint.Port(rawValue: rawPort) else {
            throw HTTPProxyBridgeError.socks("Некорректный SOCKS5 port.")
        }
        let upstream = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        self.upstream = upstream
        upstream.stateUpdateHandler = { [weak self] state in
            guard let self, !closed else { return }
            switch state {
            case .ready:
                guard case let .hostPort(_, localPort)? = upstream.currentPath?.localEndpoint else { close(); return }
                Task { [weak self] in
                    guard let self else { return }
                    var verified = await self.verifyUpstream(Int(localPort.rawValue))
                    if verified, case let .whatsApp(_, verifyTunnel) = self.mode { verified = await verifyTunnel() }
                    self.queue.async { [weak self] in
                        guard let self, !closed else { return }
                        guard verified else { close(); return }
                        negotiateSOCKS(host: host, port: targetPort)
                    }
                }
            case .waiting: close()
            case .failed:
                sendClientError(status: 502, reason: "Bad Gateway")
            default:
                break
            }
        }
        upstream.start(queue: queue)
    }

    private func negotiateSOCKS(host: String, port: Int) {
        guard let upstream else { return }
        upstream.send(content: SOCKS5Protocol.greeting, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            guard error == nil else {
                sendClientError(status: 502, reason: "Bad Gateway")
                return
            }
            receiveExactly(2, from: upstream) { [weak self] response in
                guard let self, response == Data([0x05, 0x00]) else {
                    self?.sendClientError(status: 502, reason: "Bad Gateway")
                    return
                }
                do {
                    let connectRequest = try SOCKS5Protocol.connectRequest(host: host, port: port)
                    upstream.send(content: connectRequest, completion: .contentProcessed { [weak self] error in
                        guard let self else { return }
                        guard error == nil else {
                            sendClientError(status: 502, reason: "Bad Gateway")
                            return
                        }
                        receiveSOCKSReply()
                    })
                } catch {
                    sendClientError(status: 502, reason: "Bad Gateway")
                }
            }
        })
    }

    private func receiveSOCKSReply() {
        guard let upstream else { return }
        receiveExactly(4, from: upstream) { [weak self] prefix in
            guard let self,
                  prefix.count == 4,
                  prefix[0] == 0x05,
                  prefix[1] == 0x00 else {
                self?.sendClientError(status: 502, reason: "Bad Gateway")
                return
            }
            switch prefix[3] {
            case 0x01:
                receiveExactly(6, from: upstream) { [weak self] _ in self?.beginRelay() }
            case 0x04:
                receiveExactly(18, from: upstream) { [weak self] _ in self?.beginRelay() }
            case 0x03:
                receiveExactly(1, from: upstream) { [weak self] lengthData in
                    guard let self, let length = lengthData.first else {
                        self?.sendClientError(status: 502, reason: "Bad Gateway")
                        return
                    }
                    receiveExactly(Int(length) + 2, from: upstream) { [weak self] _ in
                        self?.beginRelay()
                    }
                }
            default:
                sendClientError(status: 502, reason: "Bad Gateway")
            }
        }
    }

    private func beginRelay() {
        guard let upstream, !closed else { return }
        handshakeComplete = true
        if case .whatsApp = mode {
            relay(from: client, to: upstream)
            relay(from: upstream, to: client)
            return
        }
        guard let request = httpRequest else { close(); return }
        httpRequest = nil
        requestBuffer.removeAll()
        if request.isConnect {
            client.send(content: Data("HTTP/1.1 200 Connection Established\r\nProxy-Agent: PortGlide\r\n\r\n".utf8), completion: .contentProcessed { [weak self] error in
                guard let self, !closed, error == nil else { self?.close(); return }
                let begin = { [weak self] in
                    guard let self, !closed else { return }
                    relay(from: client, to: upstream)
                    relay(from: upstream, to: client)
                }
                if let payload = request.upstreamPayload, !payload.isEmpty {
                    upstream.send(content: payload, completion: .contentProcessed { [weak self] error in
                        guard let self, !closed, error == nil else { self?.close(); return }
                        begin()
                    })
                } else { begin() }
            })
        } else {
            upstream.send(content: request.upstreamPayload, completion: .contentProcessed { [weak self] error in
                guard let self, !closed, error == nil else { self?.close(); return }
                relay(from: upstream, to: client)
                if let body = request.body, !body.complete { forwardBody(body) }
            })
        }
    }

    private func forwardBody(_ state: HTTPRequestBody) {
        guard let upstream, !closed else { return }
        client.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] bytes, _, complete, error in
            guard let self, !closed, error == nil, let bytes, !bytes.isEmpty else { self?.close(); return }
            var body = state
            do { try body.consume(bytes) } catch { close(); return }
            upstream.send(content: bytes, completion: .contentProcessed { [weak self] error in
                guard let self, !closed, error == nil else { self?.close(); return }
                if !body.complete {
                    if complete { close() } else { forwardBody(body) }
                }
            })
        }
    }

    private func relay(from source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self, !closed else { return }
            if let data, !data.isEmpty {
                destination.send(content: data, completion: .contentProcessed { [weak self] sendError in
                    guard let self else { return }
                    if complete || error != nil || sendError != nil {
                        close()
                    } else {
                        relay(from: source, to: destination)
                    }
                })
            } else if complete || error != nil {
                close()
            } else {
                relay(from: source, to: destination)
            }
        }
    }

    private func receiveExactly(
        _ count: Int,
        from connection: NWConnection,
        completion: @escaping (Data) -> Void
    ) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] data, _, _, error in
            guard let self, !closed else { return }
            guard error == nil, let data, data.count == count else { close(); return }
            completion(data)
        }
    }

    private func sendClientError(status: Int, reason: String) {
        guard case .http = mode else { close(); return }
        let response = Data("HTTP/1.1 \(status) \(reason)\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8)
        client.send(content: response, completion: .contentProcessed { [weak self] _ in
            self?.close()
        })
    }

    private func close() {
        guard !closed else { return }
        closed = true
        client.cancel()
        upstream?.cancel()
        onClose()
    }
}
