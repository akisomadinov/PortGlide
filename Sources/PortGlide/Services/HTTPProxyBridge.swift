import Foundation
import Network

struct HTTPProxyRequest: Equatable {
    let targetHost: String
    let targetPort: Int
    let isConnect: Bool
    let upstreamPayload: Data?

    static func parse(_ data: Data) throws -> HTTPProxyRequest {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: separator) else {
            throw HTTPProxyBridgeError.incompleteRequest
        }

        let headerData = data[..<headerRange.lowerBound]
        let body = data[headerRange.upperBound...]
        guard let header = String(data: headerData, encoding: .utf8) else {
            throw HTTPProxyBridgeError.invalidRequest("Заголовки HTTP должны быть в UTF-8/ASCII.")
        }

        var lines = header.components(separatedBy: "\r\n")
        guard !lines.isEmpty else {
            throw HTTPProxyBridgeError.invalidRequest("Пустой HTTP-запрос.")
        }
        let requestParts = lines[0].split(separator: " ", maxSplits: 2).map(String.init)
        guard requestParts.count == 3 else {
            throw HTTPProxyBridgeError.invalidRequest("Некорректная стартовая строка HTTP.")
        }

        let method = requestParts[0].uppercased()
        if method == "CONNECT" {
            let target = try parseAuthority(requestParts[1], defaultPort: 443)
            return HTTPProxyRequest(
                targetHost: target.host,
                targetPort: target.port,
                isConnect: true,
                upstreamPayload: nil
            )
        }

        let target: (host: String, port: Int)
        let requestTarget: String
        if let url = URL(string: requestParts[1]), let host = url.host {
            target = (host, url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80))
            let path = url.path.isEmpty ? "/" : url.path
            requestTarget = url.query.map { "\(path)?\($0)" } ?? path
        } else {
            guard let hostHeader = lines.dropFirst().first(where: {
                $0.lowercased().hasPrefix("host:")
            }) else {
                throw HTTPProxyBridgeError.invalidRequest("В HTTP-запросе отсутствует Host.")
            }
            let authority = hostHeader.dropFirst("host:".count).trimmingCharacters(in: .whitespaces)
            target = try parseAuthority(authority, defaultPort: 80)
            requestTarget = requestParts[1]
        }

        lines[0] = "\(requestParts[0]) \(requestTarget) \(requestParts[2])"
        lines.removeAll {
            let name = $0.split(separator: ":", maxSplits: 1).first?.lowercased()
            return name == "proxy-connection" || name == "proxy-authorization"
        }
        var payload = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        payload.append(contentsOf: body)
        return HTTPProxyRequest(
            targetHost: target.host,
            targetPort: target.port,
            isConnect: false,
            upstreamPayload: payload
        )
    }

    private static func parseAuthority(
        _ rawAuthority: some StringProtocol,
        defaultPort: Int
    ) throws -> (host: String, port: Int) {
        let authority = String(rawAuthority)
        if authority.hasPrefix("[") {
            guard let closingBracket = authority.firstIndex(of: "]") else {
                throw HTTPProxyBridgeError.invalidRequest("Некорректный IPv6-адрес.")
            }
            let host = String(authority[authority.index(after: authority.startIndex)..<closingBracket])
            let portStart = authority.index(after: closingBracket)
            let portText = portStart < authority.endIndex && authority[portStart] == ":"
                ? String(authority[authority.index(after: portStart)...])
                : ""
            return try validate(host: host, port: Int(portText) ?? defaultPort)
        }

        let parts = authority.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let host = String(parts[0])
        let port = parts.count == 2 ? Int(parts[1]) : defaultPort
        guard let port else {
            throw HTTPProxyBridgeError.invalidRequest("Некорректный порт назначения.")
        }
        return try validate(host: host, port: port)
    }

    private static func validate(host: String, port: Int) throws -> (host: String, port: Int) {
        guard !host.isEmpty, host.utf8.count <= 255, (1...65535).contains(port) else {
            throw HTTPProxyBridgeError.invalidRequest("Некорректный адрес назначения.")
        }
        return (host, port)
    }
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

final class LocalProxyBridge {
    private let mode: ProxyMode

    init(mode: ProxyMode = .http) {
        self.mode = mode
    }

    private let queue = DispatchQueue(label: "io.portglide.local-proxy")
    private let lock = NSLock()
    private var listener: NWListener?
    private var sessions: [UUID: ProxyClientSession] = [:]
    private(set) var listenPort: Int?
    private(set) var socksPort: Int?

    var isRunning: Bool {
        locked { listener != nil }
    }

    func start(listenPort: Int, socksPort: Int) async throws {
        let matchesCurrentPorts = locked {
            self.listener != nil && self.listenPort == listenPort && self.socksPort == socksPort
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
            self.listenPort = listenPort
            self.socksPort = socksPort
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection, socksPort: socksPort)
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let gate = CallbackGate()
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    gate.runOnce { continuation.resume() }
                case let .failed(error), let .waiting(error):
                    self?.stop()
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

    func stop() {
        let resources = locked { () -> (NWListener?, [ProxyClientSession]) in
            let resources = (listener, Array(sessions.values))
            listener = nil
            listenPort = nil
            socksPort = nil
            sessions.removeAll()
            return resources
        }
        resources.0?.cancel()
        resources.1.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection, socksPort: Int) {
        let id = UUID()
        let session = ProxyClientSession(
            client: connection,
            mode: mode,
            socksPort: socksPort,
            queue: queue
        ) { [weak self] in
            self?.locked { self?.sessions.removeValue(forKey: id) }
        }
        let accepted = locked { () -> Bool in
            guard listener != nil else { return false }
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
    private let queue: DispatchQueue
    private let onClose: () -> Void
    private var upstream: NWConnection?
    private var requestBuffer = Data()
    private var closed = false

    init(
        client: NWConnection,
        mode: ProxyMode,
        socksPort: Int,
        queue: DispatchQueue,
        onClose: @escaping () -> Void
    ) {
        self.client = client
        self.mode = mode
        self.socksPort = socksPort
        self.queue = queue
        self.onClose = onClose
    }

    func start() {
        client.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                self?.close()
            }
        }
        client.start(queue: queue)
        switch mode {
        case .http:
            receiveRequest()
        case let .whatsApp(channel, _):
            do {
                try connectUpstream(host: channel.host, port: channel.destinationPort)
            } catch {
                close()
            }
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
                switch mode {
                case .http:
                    negotiateSOCKS(host: host, port: targetPort)
                case let .whatsApp(_, verifyTunnel):
                    // Check after connecting, before handing any bytes to a reused local port.
                    Task { [weak self] in
                        let verified = await verifyTunnel()
                        self?.queue.async { [weak self] in
                            guard let self, !closed else { return }
                            guard verified else { close(); return }
                            negotiateSOCKS(host: host, port: targetPort)
                        }
                    }
                }
            case .waiting:
                if case .whatsApp = mode { close() }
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
        guard let upstream else { return }
        if case .whatsApp = mode {
            relay(from: client, to: upstream)
            relay(from: upstream, to: client)
            return
        }
        guard let request = httpRequest else { close(); return }
        httpRequest = nil
        requestBuffer.removeAll()
        let initialPayload = request.isConnect
            ? Data("HTTP/1.1 200 Connection Established\r\nProxy-Agent: PortGlide\r\n\r\n".utf8)
            : request.upstreamPayload
        let initialTarget = request.isConnect ? client : upstream
        initialTarget.send(content: initialPayload, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            guard error == nil else {
                close()
                return
            }
            relay(from: client, to: upstream)
            relay(from: upstream, to: client)
        })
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
