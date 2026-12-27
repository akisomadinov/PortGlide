import Darwin
import Foundation
import Testing
@testable import PortGlide

@Test func whatsAppPortConflictsAreCheckedOnlyWhenEnabling() throws {
    var profile = ServerProfile.example
    try WhatsAppChannel.validatePorts(for: profile)
    for channel in WhatsAppChannel.allCases {
        profile.rdpLocalPort = channel.rawValue
        _ = try profile.validated()
        #expect(throws: UserFacingError.self) { try WhatsAppChannel.validatePorts(for: profile) }
    }
    #expect(InterfacePreferences.ordered(InterfacePreferences.services, stored: "system,ssh,socks")
            == ["system", "ssh", "socks", "whatsapp"])
}

// Use only ephemeral loopback sockets. No connection to a real profile or to WhatsApp.
private final class TestSocket: @unchecked Sendable {
    let fd: Int32
    init(_ fd: Int32 = socket(AF_INET, SOCK_STREAM, 0)) throws {
        guard fd >= 0 else { throw POSIXError(.EIO) }
        self.fd = fd
        var timeout = timeval(tv_sec: 4, tv_usec: 0)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
    }

    deinit { Darwin.close(fd) }

    func listen() throws -> Int {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &address) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
                guard Darwin.bind(fd, ptr, size) == 0, Darwin.listen(fd, 4) == 0,
                      getsockname(fd, ptr, &size) == 0 else { throw POSIXError(.EADDRINUSE) }
            }
        }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    func connect(port: Int) throws {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        address.sin_port = UInt16(port).bigEndian
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { throw POSIXError(.ECONNREFUSED) }
    }

    func read(_ count: Int) throws -> [UInt8] {
        var data = [UInt8](repeating: 0, count: count)
        let n = recv(fd, &data, count, MSG_WAITALL)
        if n < 0 && errno == ECONNRESET { return [] }
        guard n >= 0 else { throw POSIXError(.EIO) }
        return Array(data.prefix(n))
    }

    func write(_ data: [UInt8]) throws {
        guard send(fd, data, data.count, 0) == data.count else { throw POSIXError(.EIO) }
    }
}

private func exercise(
    _ mode: ProxyMode,
    request: [UInt8] = [],
    verifyUpstream: @escaping ProxyUpstreamVerifier = { _ in true },
    check: @escaping (TestSocket, TestSocket) throws -> Void
) async throws {
    let socks = try TestSocket()
    let socksPort = try socks.listen()
    let port = try TestSocket().listen()
    let bridge = LocalProxyBridge(mode: mode, verifyUpstream: verifyUpstream, authorizePeer: { _, _ in true })
    try await bridge.start(listenPort: port, socksPort: socksPort)
    defer { bridge.stop() }
    // Blocking socket reads must not occupy the executor needed for verifyTunnel.
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let client = try TestSocket()
                try client.connect(port: port)
                if !request.isEmpty { try client.write(request) }
                let server = try TestSocket(accept(socks.fd, nil, nil))
                try check(client, server)
                continuation.resume()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

@Test(arguments: WhatsAppChannel.allCases)
func whatsAppRelaysOnlyTheFixedDestination(_ channel: WhatsAppChannel) async throws {
    let (host, port) = channel == .chat ? ("g.whatsapp.net", 5222) : ("whatsapp.net", 443)
    try await exercise(.whatsApp(channel, verifyTunnel: { true })) { client, server in
        let payload = Array("CONNECT unrelated.example:443 HTTP/1.1\r\n\r\n".utf8)
        try client.write(payload)
        #expect(try server.read(3) == [5, 1, 0])
        try server.write([5, 0])
        let target = try SOCKS5Protocol.connectRequest(host: host, port: port)
        #expect(try server.read(target.count) == Array(target))
        try server.write([5, 0, 0, 1, 127, 0, 0, 1, 0, 1, 42])
        #expect(try server.read(payload.count) == payload)
        #expect(try client.read(1) == [42])
    }
}

@Test func whatsAppRejectsAReplacedTunnelBeforeSendingAnything() async throws {
    try await exercise(.whatsApp(.chat, verifyTunnel: { false })) { client, server in
        let sentToServer = try server.read(1)
        #expect(sentToServer.isEmpty)
        let sentToClient = try client.read(1)
        #expect(sentToClient.isEmpty)
    }
}

@Test func whatsAppClosesWithoutAnHTTPResponseIfSOCKSFails() async throws {
    try await exercise(.whatsApp(.media, verifyTunnel: { true })) { client, server in
        #expect(try server.read(3) == [5, 1, 0])
        try server.write([5, 255])
        let sentToClient = try client.read(1)
        #expect(sentToClient.isEmpty)
    }
}

@Test func httpConnectKeepsItsOwnHandshake() async throws {
    let request = Array("CONNECT chat.example:443 HTTP/1.1\r\n\r\n".utf8)
    try await exercise(.http, request: request) { client, server in
        let greeting = try server.read(3)
        #expect(greeting == [5, 1, 0])
        try server.write([5, 0])
        let target = try SOCKS5Protocol.connectRequest(host: "chat.example", port: 443)
        #expect(try server.read(target.count) == Array(target))
        try server.write([5, 0, 0, 3, 1, 97, 0, 1])
        let response = Array("HTTP/1.1 200 Connection Established\r\nProxy-Agent: PortGlide\r\n\r\n".utf8)
        #expect(try client.read(response.count) == response)
        try client.write([99])
        #expect(try server.read(1) == [99])
    }
}

@Test func httpRejectsReplacedSocksPeerBeforeSendingBytes() async throws {
    let request = Array("CONNECT chat.example:443 HTTP/1.1\r\n\r\n".utf8)
    try await exercise(.http, request: request, verifyUpstream: { _ in false }) { client, server in
        let serverBytes = try server.read(1)
        let clientBytes = try client.read(1)
        #expect(serverBytes.isEmpty)
        #expect(clientBytes.isEmpty)
    }
}

@Test func httpDeniesLocalPeerBeforeOpeningBackend() async throws {
    let socks = try TestSocket()
    let port = try TestSocket().listen()
    let backend = try socks.listen()
    let bridge = LocalProxyBridge(verifyUpstream: { _ in true }, authorizePeer: { _, _ in false })
    try await bridge.start(listenPort: port, socksPort: backend)
    defer { bridge.stop() }
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        DispatchQueue.global().async {
            continuation.resume(with: Result {
                let client = try TestSocket()
                try client.connect(port: port)
                #expect(try client.read(1).isEmpty)
                var pending = pollfd(fd: socks.fd, events: Int16(POLLIN), revents: 0)
                #expect(poll(&pending, 1, 100) == 0)
            })
        }
    }
}

@MainActor
@Test func bridgesForDifferentProfilesRemainAvailable() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let manager = SystemProxyManager(stateURL: directory.appendingPathComponent("system-proxy.json"))
    var first = ServerProfile.example
    var second = ServerProfile.example
    second.id = UUID()
    // These are short-lived reservations; release before starting the listeners.
    let firstPort = try TestSocket().listen(), secondPort = try TestSocket().listen()
    first.systemProxyPort = firstPort
    second.systemProxyPort = secondPort
    defer { manager.stopLocalBridge(for: first); manager.stopLocalBridge(for: second) }
    try await manager.startLocalBridge(for: first, verify: { _ in false })
    try await manager.startLocalBridge(for: second, verify: { _ in false })
    try TestSocket().connect(port: firstPort)
    try TestSocket().connect(port: secondPort)
}
