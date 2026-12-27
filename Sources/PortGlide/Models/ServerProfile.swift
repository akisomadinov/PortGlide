import Foundation
import Network

struct ServerProfile: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var flag: String
    var sshAlias: String
    var proxySSHAlias: String?
    var serverWorkHosts: [String]?
    var proxyPort: Int
    var systemProxyPort: Int
    var rdpLocalPort: Int
    var rdpTargetHost: String
    var rdpTargetPort: Int
    var remoteVPNService: String
    var vpnConfigPath: String
    var deviceVPN: DeviceVPNSettings?
    var remoteVPNIdentityPath: String?

    var personalProxySSHAlias: String { proxySSHAlias ?? sshAlias }

    var usesPrivateServerVPN: Bool { remoteVPNService == "portglide-work-vpn.service" }

    init(
        id: UUID = UUID(),
        name: String,
        flag: String,
        sshAlias: String,
        proxySSHAlias: String? = nil,
        proxyPort: Int,
        systemProxyPort: Int? = nil,
        rdpLocalPort: Int,
        rdpTargetHost: String,
        rdpTargetPort: Int = 3389,
        remoteVPNService: String = "",
        vpnConfigPath: String = ""
    ) {
        self.id = id
        self.name = name
        self.flag = flag
        self.sshAlias = sshAlias
        self.proxySSHAlias = proxySSHAlias
        self.proxyPort = proxyPort
        self.systemProxyPort = systemProxyPort ?? Self.defaultSystemProxyPort(for: proxyPort)
        self.rdpLocalPort = rdpLocalPort
        self.rdpTargetHost = rdpTargetHost
        self.rdpTargetPort = rdpTargetPort
        self.remoteVPNService = remoteVPNService
        self.vpnConfigPath = vpnConfigPath
    }

    static let example = ServerProfile(
        name: "Example VPS",
        flag: "🌐",
        sshAlias: "my-vps",
        proxyPort: 1089,
        rdpLocalPort: 13389,
        rdpTargetHost: "192.0.2.10",
        remoteVPNService: "openvpn-client@client"
    )

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case flag
        case sshAlias
        case proxySSHAlias
        case serverWorkHosts
        case proxyPort
        case systemProxyPort
        case rdpLocalPort
        case rdpTargetHost
        case rdpTargetPort
        case remoteVPNService
        case vpnConfigPath
        case deviceVPN
        case remoteVPNIdentityPath
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        flag = try container.decode(String.self, forKey: .flag)
        sshAlias = try container.decode(String.self, forKey: .sshAlias)
        proxySSHAlias = try container.decodeIfPresent(String.self, forKey: .proxySSHAlias)
        serverWorkHosts = try container.decodeIfPresent([String].self, forKey: .serverWorkHosts)
        proxyPort = try container.decode(Int.self, forKey: .proxyPort)
        systemProxyPort = try container.decodeIfPresent(Int.self, forKey: .systemProxyPort)
            ?? Self.defaultSystemProxyPort(for: proxyPort)
        rdpLocalPort = try container.decode(Int.self, forKey: .rdpLocalPort)
        rdpTargetHost = try container.decode(String.self, forKey: .rdpTargetHost)
        rdpTargetPort = try container.decode(Int.self, forKey: .rdpTargetPort)
        remoteVPNService = try container.decode(String.self, forKey: .remoteVPNService)
        deviceVPN = try container.decodeIfPresent(DeviceVPNSettings.self, forKey: .deviceVPN)
        remoteVPNIdentityPath = try container.decodeIfPresent(String.self, forKey: .remoteVPNIdentityPath)
        vpnConfigPath = try container.decode(String.self, forKey: .vpnConfigPath)
    }

    func validated() throws -> ServerProfile {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw ProfileValidationError.emptyName }
        guard Self.matches(sshAlias, pattern: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#) else {
            throw ProfileValidationError.invalidSSHAlias
        }
        let proxyAlias = proxySSHAlias?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let proxyAlias, !proxyAlias.isEmpty,
           !Self.matches(proxyAlias, pattern: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#) {
            throw ProfileValidationError.invalidSSHAlias
        }
        if usesPrivateServerVPN && (deviceVPN != nil || remoteVPNIdentityPath?.hasPrefix("/") != true) {
            throw UserFacingError("Укажите локальный файл клиентского сертификата для VPN на VPS.")
        }
        guard (serverWorkHosts ?? []).count <= 128, (serverWorkHosts ?? []).allSatisfy(Self.isTargetHost) else {
            throw ProfileValidationError.invalidTargetHost
        }
        let localPorts = [proxyPort, systemProxyPort, rdpLocalPort] + [deviceVPN?.relayPort].compactMap { $0 }
        if let deviceVPN {
            let hosts = Set((deviceVPN.workHosts ?? []) + [rdpTargetHost])
            let aliases = deviceVPN.workAliases ?? [:]
            let dnsLabel = #"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"#
            guard Self.matches(deviceVPN.profileID, pattern: #"^[0-9]{1,32}$"#),
                  (deviceVPN.workHosts ?? []).count <= 128,
                  hosts.allSatisfy({ IPv4Address($0) != nil }),
                  aliases.count <= 256, aliases.allSatisfy({ name, address in
                      name.utf8.count <= 253 && !name.hasSuffix(".local")
                          && name.contains(where: { $0.isLetter || $0 == "-" })
                          && hosts.contains(address)
                          && Self.matches(name, pattern: "^\(dnsLabel)(?:\\.\(dnsLabel))+$")
                  }) else { throw ProfileValidationError.invalidDeviceVPN }
        }
        guard localPorts.allSatisfy({ (1024...65535).contains($0) }) else {
            throw ProfileValidationError.invalidLocalPort
        }
        guard Set(localPorts).count == localPorts.count else { throw ProfileValidationError.duplicateLocalPort }
        guard Self.isTargetHost(rdpTargetHost) else {
            throw ProfileValidationError.invalidTargetHost
        }
        guard (1...65535).contains(rdpTargetPort) else {
            throw ProfileValidationError.invalidTargetPort
        }
        if !remoteVPNService.isEmpty,
           !Self.matches(remoteVPNService, pattern: #"^[A-Za-z0-9@_.][A-Za-z0-9@_.-]*$"#) {
            throw ProfileValidationError.invalidServiceName
        }

        var copy = self
        copy.name = trimmedName
        copy.sshAlias = sshAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.proxySSHAlias = proxyAlias.flatMap { $0.isEmpty ? nil : $0 }
        copy.rdpTargetHost = rdpTargetHost.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.remoteVPNService = remoteVPNService.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.vpnConfigPath = vpnConfigPath.trimmingCharacters(in: .whitespacesAndNewlines)
        return copy
    }

    static func isTargetHost(_ host: String) -> Bool {
        if IPv4Address(host) != nil || IPv6Address(host) != nil { return true }
        let candidate = host.hasSuffix(".") ? String(host.dropLast()) : host
        guard !candidate.isEmpty, candidate.utf8.count <= 253 else { return false }
        return candidate.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
            matches(String($0), pattern: #"^[A-Za-z0-9_](?:[A-Za-z0-9_-]{0,61}[A-Za-z0-9_])?$"#)
        }
    }

    private static func matches(_ value: String, pattern: String) -> Bool {
        value.range(of: pattern, options: .regularExpression) == value.startIndex..<value.endIndex
    }

    static func defaultSystemProxyPort(for proxyPort: Int) -> Int {
        proxyPort <= 55535 ? proxyPort + 10000 : proxyPort - 10000
    }

    var remoteVPNInstance: String? {
        let prefix = "openvpn-client@"
        guard remoteVPNService.hasPrefix(prefix) else { return nil }
        let instance = String(remoteVPNService.dropFirst(prefix.count))
        guard !instance.isEmpty,
              Self.matches(instance, pattern: #"^[A-Za-z0-9_.-]+$"#) else { return nil }
        return instance
    }
}

enum ProfileValidationError: LocalizedError, Equatable {
    case emptyName
    case invalidSSHAlias
    case invalidLocalPort
    case duplicateLocalPort
    case invalidTargetHost
    case invalidTargetPort
    case invalidServiceName
    case invalidDeviceVPN

    var errorDescription: String? {
        switch self {
        case .emptyName: return "Укажите название страны."
        case .invalidSSHAlias: return "SSH alias может содержать только буквы, цифры, точку, _ и -."
        case .invalidLocalPort: return "Локальные порты должны быть в диапазоне 1024…65535."
        case .duplicateLocalPort: return "Для SOCKS5, системного proxy и RDP нужны разные локальные порты."
        case .invalidTargetHost: return "Некорректный адрес RDP target."
        case .invalidTargetPort: return "RDP target port должен быть в диапазоне 1…65535."
        case .invalidDeviceVPN: return "Проверьте ID профиля OpenVPN Connect, рабочие адреса и доменные имена."
        case .invalidServiceName: return "Некорректное имя удалённого VPN-сервиса."
        }
    }
}
