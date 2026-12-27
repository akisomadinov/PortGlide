import Foundation

// The desktop client sends raw TCP for chat and end-to-end TLS for media.
// Only these destinations are allowed. Never derive a destination from client bytes.
enum WhatsAppChannel: Int, CaseIterable {
    case chat = 5222
    case media = 7777

    var host: String { self == .chat ? "g.whatsapp.net" : "whatsapp.net" }
    var destinationPort: Int { self == .chat ? 5222 : 443 }

    static func validatePorts(for profile: ServerProfile) throws {
        let reserved = [profile.proxyPort, profile.systemProxyPort, profile.rdpLocalPort]
            + [profile.deviceVPN?.relayPort].compactMap { $0 }
        if let conflict = allCases.first(where: { reserved.contains($0.rawValue) }) {
            throw UserFacingError("Порт \(conflict.rawValue) уже используется в профиле.")
        }
    }
}

@MainActor
final class WhatsAppProxy {
    private var bridges: [LocalProxyBridge] = []

    var isRunning: Bool {
        bridges.count == WhatsAppChannel.allCases.count && bridges.allSatisfy(\.isRunning)
    }

    func start(socksPort: Int, profileID: UUID, verifyUpstream: @escaping ProxyUpstreamVerifier,
               verifyTunnel: @escaping @MainActor @Sendable () async -> Bool) async throws {
        guard bridges.isEmpty else { throw UserFacingError("Прокси WhatsApp уже запущен.") }
        do {
            for channel in WhatsAppChannel.allCases {
                let scope = "proxy:\(profileID.uuidString.lowercased())"
                let bridge = LocalProxyBridge(mode: .whatsApp(channel, verifyTunnel: verifyTunnel), verifyUpstream: verifyUpstream,
                                              authorizePeer: { endpoint, port in
                    await LocalPeerAccess.shared.authorize(endpoint, listenerPort: port, scope: scope)
                })
                bridges.append(bridge)
                try await bridge.start(listenPort: channel.rawValue, socksPort: socksPort)
            }
            guard isRunning, await verifyTunnel() else {
                throw UserFacingError("Соединение с SOCKS5 прервалось.")
            }
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        bridges.forEach { $0.stop() }
        bridges.removeAll()
    }
}
