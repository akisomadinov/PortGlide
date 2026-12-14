import Foundation

struct ProxyEndpointConfiguration: Codable, Equatable {
    let enabled: Bool
    let server: String
    let port: Int
    let authenticated: Bool

    static func parse(_ output: String) throws -> ProxyEndpointConfiguration {
        let values = KeyValueOutputParser.parse(output)
        guard let enabled = values["Enabled"],
              let server = values["Server"],
              let portText = values["Port"],
              let port = Int(portText) else {
            throw SystemProxyError.invalidSystemOutput("Не удалось прочитать настройки proxy macOS.")
        }
        return ProxyEndpointConfiguration(
            enabled: enabled == "Yes",
            server: server == "(null)" ? "" : server,
            port: port,
            authenticated: values["Authenticated Proxy Enabled"] == "1"
        )
    }
}

struct AutoProxyConfiguration: Codable, Equatable {
    let enabled: Bool
    let url: String

    static func parse(_ output: String) throws -> AutoProxyConfiguration {
        let values = KeyValueOutputParser.parse(output)
        guard let enabled = values["Enabled"], let url = values["URL"] else {
            throw SystemProxyError.invalidSystemOutput("Не удалось прочитать PAC-настройки macOS.")
        }
        return AutoProxyConfiguration(
            enabled: enabled == "Yes",
            url: url == "(null)" ? "" : url
        )
    }
}

struct NetworkProxySnapshot: Codable, Equatable {
    let networkService: String
    let web: ProxyEndpointConfiguration
    let secureWeb: ProxyEndpointConfiguration
    let socks: ProxyEndpointConfiguration
    let autoProxy: AutoProxyConfiguration
    let autoDiscoveryEnabled: Bool
    let bypassDomains: [String]

    var hasEnabledProxy: Bool {
        web.enabled || secureWeb.enabled || socks.enabled || autoProxy.enabled || autoDiscoveryEnabled
    }

    var hasAuthenticatedProxy: Bool {
        web.authenticated || secureWeb.authenticated || socks.authenticated
    }
}

struct StoredSystemProxySession: Codable, Equatable {
    let profileID: UUID
    let socksPort: Int
    let bridgePort: Int
    let snapshot: NetworkProxySnapshot
}

enum KeyValueOutputParser {
    static func parse(_ output: String) -> [String: String] {
        output.split(whereSeparator: \Character.isNewline).reduce(into: [:]) { result, line in
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return }
            result[String(parts[0]).trimmingCharacters(in: .whitespaces)] =
                String(parts[1]).trimmingCharacters(in: .whitespaces)
        }
    }
}

enum NetworkServiceResolver {
    static func interfaceName(fromRouteOutput output: String) -> String? {
        KeyValueOutputParser.parse(output)["interface"]
    }

    static func serviceName(for interfaceName: String, serviceOrderOutput: String) -> String? {
        let lines = serviceOrderOutput.components(separatedBy: .newlines)
        for (index, line) in lines.enumerated() where line.hasPrefix("(") && !line.hasPrefix("(Hardware Port:") {
            guard index + 1 < lines.count,
                  lines[index + 1].contains("Device: \(interfaceName)") else {
                continue
            }
            guard let closingParenthesis = line.firstIndex(of: ")") else { continue }
            let service = line[line.index(after: closingParenthesis)...]
                .trimmingCharacters(in: .whitespaces)
            if !service.hasPrefix("*") && !service.isEmpty {
                return service
            }
        }
        return nil
    }
}

enum ShellArgumentEscaper {
    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    static func appleScriptString(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
    }
}

enum SystemProxyCommandBuilder {
    private static let networkSetup = "/usr/sbin/networksetup"
    private static let bridgeBypassDomains = ["localhost", "127.0.0.1", "::1", "*.local", "<local>"]

    static func enable(networkService: String, bridgePort: Int) -> String {
        let service = ShellArgumentEscaper.quote(networkService)
        let endpoint = "127.0.0.1 \(bridgePort) off"
        return [
            "\(networkSetup) -setproxyautodiscovery \(service) off",
            "\(networkSetup) -setautoproxystate \(service) off",
            "\(networkSetup) -setsocksfirewallproxystate \(service) off",
            "\(networkSetup) -setwebproxy \(service) \(endpoint)",
            "\(networkSetup) -setsecurewebproxy \(service) \(endpoint)",
            bypassCommand(networkService: networkService, domains: bridgeBypassDomains)
        ].joined(separator: " && ")
    }

    static func restore(_ snapshot: NetworkProxySnapshot) -> String {
        let service = ShellArgumentEscaper.quote(snapshot.networkService)
        var commands = [
            "\(networkSetup) -setwebproxystate \(service) off",
            "\(networkSetup) -setsecurewebproxystate \(service) off"
        ]
        if !snapshot.web.server.isEmpty, snapshot.web.port > 0 {
            commands.append(proxyCommand("-setwebproxy", service: service, endpoint: snapshot.web))
        }
        if !snapshot.secureWeb.server.isEmpty, snapshot.secureWeb.port > 0 {
            commands.append(proxyCommand("-setsecurewebproxy", service: service, endpoint: snapshot.secureWeb))
        }
        commands.append("\(networkSetup) -setsocksfirewallproxystate \(service) \(onOff(snapshot.socks.enabled))")
        commands.append("\(networkSetup) -setautoproxystate \(service) \(onOff(snapshot.autoProxy.enabled))")
        commands.append("\(networkSetup) -setproxyautodiscovery \(service) \(onOff(snapshot.autoDiscoveryEnabled))")
        commands.append(bypassCommand(networkService: snapshot.networkService, domains: snapshot.bypassDomains))
        return commands.joined(separator: " && ")
    }

    private static func proxyCommand(
        _ option: String,
        service: String,
        endpoint: ProxyEndpointConfiguration
    ) -> String {
        let server = ShellArgumentEscaper.quote(endpoint.server)
        return "\(networkSetup) \(option) \(service) \(server) \(endpoint.port) off"
            + " && \(networkSetup) \(option)state \(service) \(onOff(endpoint.enabled))"
    }

    private static func bypassCommand(networkService: String, domains: [String]) -> String {
        let service = ShellArgumentEscaper.quote(networkService)
        let values = domains.isEmpty
            ? "Empty"
            : domains.map(ShellArgumentEscaper.quote).joined(separator: " ")
        return "\(networkSetup) -setproxybypassdomains \(service) \(values)"
    }

    private static func onOff(_ enabled: Bool) -> String {
        enabled ? "on" : "off"
    }
}

enum SystemProxyError: LocalizedError, Equatable {
    case invalidSystemOutput(String)
    case unavailableNetworkService
    case existingProxy(String)
    case activeForAnotherProfile
    case administratorAccessDenied

    var errorDescription: String? {
        switch self {
        case let .invalidSystemOutput(message), let .existingProxy(message):
            return message
        case .unavailableNetworkService:
            return "Не удалось определить активную сетевую службу macOS."
        case .activeForAnotherProfile:
            return "Системный proxy уже включён для другого профиля. Сначала выключите его там."
        case .administratorAccessDenied:
            return "Настройки macOS не изменены: доступ администратора не подтверждён."
        }
    }
}

@MainActor
final class SystemProxyManager {
    private let runner: CommandRunner
    private let bridge: LocalProxyBridge
    private let stateURL: URL
    private var storedSession: StoredSystemProxySession?

    init(
        runner: CommandRunner = CommandRunner(),
        bridge: LocalProxyBridge = LocalProxyBridge(),
        stateURL: URL? = nil
    ) {
        self.runner = runner
        self.bridge = bridge
        self.stateURL = stateURL ?? Self.defaultStateURL
        storedSession = try? Self.loadSession(from: self.stateURL)
    }

    static var hasPersistedSession: Bool {
        FileManager.default.fileExists(atPath: defaultStateURL.path)
    }

    func hasSession(for profile: ServerProfile) -> Bool {
        storedSession?.profileID == profile.id
    }

    func startLocalBridge(for profile: ServerProfile) async throws {
        try await bridge.start(listenPort: profile.systemProxyPort, socksPort: profile.proxyPort)
    }

    func stopLocalBridge() { bridge.stop() }

    func enable(for profile: ServerProfile) async throws {
        if let storedSession {
            guard storedSession.profileID == profile.id else {
                throw SystemProxyError.activeForAnotherProfile
            }
            try await bridge.start(listenPort: storedSession.bridgePort, socksPort: storedSession.socksPort)
            if !(await isApplied(storedSession)) {
                try await runAsAdministrator(SystemProxyCommandBuilder.enable(
                    networkService: storedSession.snapshot.networkService,
                    bridgePort: storedSession.bridgePort
                ))
                guard await isApplied(storedSession) else {
                    throw SystemProxyError.invalidSystemOutput(
                        "macOS не применила HTTP/HTTPS proxy. Нажмите «Выключить», чтобы восстановить настройки."
                    )
                }
            }
            return
        }

        let networkService = try await activeNetworkService()
        let snapshot = try await snapshot(networkService: networkService)
        if snapshot.hasEnabledProxy {
            throw SystemProxyError.existingProxy(
                "В службе «\(networkService)» уже включён другой proxy или PAC. Выключите его перед запуском PortGlide."
            )
        }
        if snapshot.hasAuthenticatedProxy {
            throw SystemProxyError.existingProxy(
                "В службе «\(networkService)» сохранён proxy с авторизацией. PortGlide не будет перезаписывать его credentials."
            )
        }

        let bridgeWasRunning = bridge.isRunning && bridge.listenPort == profile.systemProxyPort && bridge.socksPort == profile.proxyPort
        try await bridge.start(listenPort: profile.systemProxyPort, socksPort: profile.proxyPort)
        let session = StoredSystemProxySession(
            profileID: profile.id,
            socksPort: profile.proxyPort,
            bridgePort: profile.systemProxyPort,
            snapshot: snapshot
        )
        try persist(session)
        storedSession = session
        do {
            try await runAsAdministrator(SystemProxyCommandBuilder.enable(
                networkService: networkService,
                bridgePort: profile.systemProxyPort
            ))
        } catch {
            if !(await usesBridgeEndpoint(session)) {
                storedSession = nil
                try? FileManager.default.removeItem(at: stateURL)
                if !bridgeWasRunning { bridge.stop() }
            }
            throw error
        }
        guard await isApplied(session) else {
            throw SystemProxyError.invalidSystemOutput(
                "macOS не применила HTTP/HTTPS proxy. Нажмите «Выключить», чтобы восстановить настройки."
            )
        }
    }

    func disable(for profile: ServerProfile, keepBridge: Bool = false) async throws {
        guard let session = storedSession else {
            if !keepBridge { bridge.stop() }
            return
        }
        guard session.profileID == profile.id else {
            throw SystemProxyError.activeForAnotherProfile
        }
        try await runAsAdministrator(SystemProxyCommandBuilder.restore(session.snapshot))
        guard await isRestored(session.snapshot) else {
            throw SystemProxyError.invalidSystemOutput(
                "Не удалось полностью восстановить предыдущие настройки proxy macOS. Повторите выключение."
            )
        }
        if !keepBridge { bridge.stop() }
        storedSession = nil
        try? FileManager.default.removeItem(at: stateURL)
    }

    func state(for profile: ServerProfile, socksIsActive: Bool) async -> ConnectionState {
        guard let session = storedSession, session.profileID == profile.id else {
            return .idle
        }
        guard socksIsActive else {
            return .warning("Включён, но SOCKS5 не работает")
        }
        do {
            try await bridge.start(listenPort: session.bridgePort, socksPort: session.socksPort)
            return await isApplied(session)
                ? .active("Системный proxy включён")
                : .warning("Настройки macOS были изменены")
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func activeNetworkService() async throws -> String {
        let route = try await runner.run("/sbin/route", arguments: ["-n", "get", "default"])
        let serviceOrder = try await runner.run("/usr/sbin/networksetup", arguments: ["-listnetworkserviceorder"])
        guard let interface = NetworkServiceResolver.interfaceName(fromRouteOutput: route.output),
              let service = NetworkServiceResolver.serviceName(
                for: interface,
                serviceOrderOutput: serviceOrder.output
              ) else {
            throw SystemProxyError.unavailableNetworkService
        }
        return service
    }

    private func snapshot(networkService: String) async throws -> NetworkProxySnapshot {
        async let web = proxyEndpoint(option: "-getwebproxy", networkService: networkService)
        async let secureWeb = proxyEndpoint(option: "-getsecurewebproxy", networkService: networkService)
        async let socks = proxyEndpoint(option: "-getsocksfirewallproxy", networkService: networkService)
        async let autoProxy = autoProxy(networkService: networkService)
        async let autoDiscovery = autoDiscovery(networkService: networkService)
        async let bypassDomains = bypassDomains(networkService: networkService)
        return try await NetworkProxySnapshot(
            networkService: networkService,
            web: web,
            secureWeb: secureWeb,
            socks: socks,
            autoProxy: autoProxy,
            autoDiscoveryEnabled: autoDiscovery,
            bypassDomains: bypassDomains
        )
    }

    private func proxyEndpoint(
        option: String,
        networkService: String
    ) async throws -> ProxyEndpointConfiguration {
        let result = try await runner.run("/usr/sbin/networksetup", arguments: [option, networkService])
        return try ProxyEndpointConfiguration.parse(result.output)
    }

    private func autoProxy(networkService: String) async throws -> AutoProxyConfiguration {
        let result = try await runner.run(
            "/usr/sbin/networksetup",
            arguments: ["-getautoproxyurl", networkService]
        )
        return try AutoProxyConfiguration.parse(result.output)
    }

    private func autoDiscovery(networkService: String) async throws -> Bool {
        let result = try await runner.run(
            "/usr/sbin/networksetup",
            arguments: ["-getproxyautodiscovery", networkService]
        )
        return KeyValueOutputParser.parse(result.output)["Auto Proxy Discovery"] == "On"
    }

    private func bypassDomains(networkService: String) async throws -> [String] {
        let result = try await runner.run(
            "/usr/sbin/networksetup",
            arguments: ["-getproxybypassdomains", networkService]
        )
        if result.output.contains("aren't any bypass domains") {
            return []
        }
        return result.output.split(whereSeparator: \Character.isNewline).map(String.init)
    }

    private func isApplied(_ session: StoredSystemProxySession) async -> Bool {
        guard let web = try? await proxyEndpoint(
            option: "-getwebproxy",
            networkService: session.snapshot.networkService
        ), let secure = try? await proxyEndpoint(
            option: "-getsecurewebproxy",
            networkService: session.snapshot.networkService
        ) else {
            return false
        }
        return web.enabled
            && secure.enabled
            && web.server == "127.0.0.1"
            && secure.server == "127.0.0.1"
            && web.port == session.bridgePort
            && secure.port == session.bridgePort
    }

    private func usesBridgeEndpoint(_ session: StoredSystemProxySession) async -> Bool {
        guard let web = try? await proxyEndpoint(
            option: "-getwebproxy",
            networkService: session.snapshot.networkService
        ), let secure = try? await proxyEndpoint(
            option: "-getsecurewebproxy",
            networkService: session.snapshot.networkService
        ) else {
            return true
        }
        return (web.enabled && web.server == "127.0.0.1" && web.port == session.bridgePort)
            || (secure.enabled && secure.server == "127.0.0.1" && secure.port == session.bridgePort)
    }

    private func isRestored(_ snapshot: NetworkProxySnapshot) async -> Bool {
        guard let current = try? await self.snapshot(networkService: snapshot.networkService) else {
            return false
        }
        return endpoint(current.web, matches: snapshot.web)
            && endpoint(current.secureWeb, matches: snapshot.secureWeb)
            && endpoint(current.socks, matches: snapshot.socks)
            && current.autoProxy == snapshot.autoProxy
            && current.autoDiscoveryEnabled == snapshot.autoDiscoveryEnabled
            && Set(current.bypassDomains) == Set(snapshot.bypassDomains)
    }

    private func endpoint(
        _ current: ProxyEndpointConfiguration,
        matches expected: ProxyEndpointConfiguration
    ) -> Bool {
        guard current.enabled == expected.enabled else { return false }
        guard !expected.server.isEmpty else { return true }
        return current.server == expected.server
            && current.port == expected.port
            && current.authenticated == expected.authenticated
    }

    private func runAsAdministrator(_ shellScript: String) async throws {
        let script = "do shell script \"\(ShellArgumentEscaper.appleScriptString(shellScript))\" with administrator privileges"
        do {
            _ = try await runner.run("/usr/bin/osascript", arguments: ["-e", script])
        } catch let error as CommandError {
            if error.localizedDescription.localizedCaseInsensitiveContains("canceled")
                || error.localizedDescription.localizedCaseInsensitiveContains("cancelled") {
                throw SystemProxyError.administratorAccessDenied
            }
            throw error
        }
    }

    private func persist(_ session: StoredSystemProxySession) throws {
        let directory = stateURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(session).write(to: stateURL, options: .atomic)
    }

    private static func loadSession(from url: URL) throws -> StoredSystemProxySession {
        try JSONDecoder().decode(StoredSystemProxySession.self, from: Data(contentsOf: url))
    }

    private static var defaultStateURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("PortGlide", isDirectory: true)
            .appendingPathComponent("system-proxy.json")
    }
}
