import Foundation
import Testing
@testable import PortGlide

@Test func exampleProfileIsValid() throws {
    let profile = try ServerProfile.example.validated()
    #expect(profile.sshAlias == "my-vps")
    #expect(profile.proxyPort == 1089)
    #expect(profile.systemProxyPort == 11089)
    #expect(profile.rdpLocalPort == 13389)
}

@Test func legacyProfileGetsDefaultSystemProxyPort() throws {
    let json = """
    {
      "id": "00000000-0000-0000-0000-000000000001",
      "name": "Legacy",
      "flag": "🌐",
      "sshAlias": "legacy-vps",
      "proxyPort": 1089,
      "rdpLocalPort": 13389,
      "rdpTargetHost": "192.0.2.10",
      "rdpTargetPort": 3389,
      "remoteVPNService": "",
      "vpnConfigPath": ""
    }
    """
    let profile = try JSONDecoder().decode(ServerProfile.self, from: Data(json.utf8))
    #expect(profile.systemProxyPort == 11089)
    #expect(profile.personalProxySSHAlias == profile.sshAlias)
}

@Test func separateProxyAliasDoesNotChangeWorkAccess() throws {
    var profile = ServerProfile.example
    profile.proxySSHAlias = " personal-proxy "
    let validated = try profile.validated()
    let restored = try JSONDecoder().decode(ServerProfile.self, from: JSONEncoder().encode(validated))
    #expect(restored.personalProxySSHAlias == "personal-proxy")
    #expect(DeviceSOCKS.configuration(for: restored, kind: .proxy).alias == "personal-proxy")
    #expect(DeviceSOCKS.configuration(for: restored, kind: .proxy).workAlias == "my-vps")
    #expect(DeviceSOCKS.configuration(for: restored, kind: .rdp).alias == "my-vps")
    #expect(SSHCommands.checkAccess(for: restored).contains("my-vps"))
    profile.proxySSHAlias = " "
    #expect(try profile.validated().personalProxySSHAlias == "my-vps")
    profile.proxySSHAlias = "invalid; command"
    #expect(throws: ProfileValidationError.invalidSSHAlias) { try profile.validated() }
}

@Test func rejectsDuplicateSystemProxyPort() {
    var profile = ServerProfile.example
    profile.systemProxyPort = profile.proxyPort
    #expect(throws: ProfileValidationError.duplicateLocalPort) {
        try profile.validated()
    }
}

@Test func workHostnamesCanOnlyUseConfiguredVPNAddresses() throws {
    var profile = ServerProfile.example
    profile.remoteVPNService = ""
    profile.deviceVPN = DeviceVPNSettings(profileID: "123", relayPort: 11980, workHosts: ["192.0.2.20"],
                                          workAliases: ["jira.example": "192.0.2.20"])
    let restored = try JSONDecoder().decode(ServerProfile.self, from: JSONEncoder().encode(profile))
    #expect(try restored.validated().deviceVPN?.workAliases == ["jira.example": "192.0.2.20"])
    profile.deviceVPN?.workAliases = ["jira.example": "192.0.2.21"]
    #expect(throws: ProfileValidationError.invalidDeviceVPN) { try profile.validated() }
    profile.deviceVPN?.workAliases = ["jira.local": "192.0.2.20"]
    #expect(throws: ProfileValidationError.invalidDeviceVPN) { try profile.validated() }
}

@Test func rejectsInjectedAlias() {
    var profile = ServerProfile.example
    profile.sshAlias = "my-vps; rm -rf /"
    #expect(throws: ProfileValidationError.invalidSSHAlias) {
        try profile.validated()
    }
}

@Test func rejectsInjectedServiceName() {
    var profile = ServerProfile.example
    profile.remoteVPNService = "openvpn; reboot"
    #expect(throws: ProfileValidationError.invalidServiceName) {
        try profile.validated()
    }
}

@Test func proxyConfigurationUsesProfileAliasAndPort() {
    let configuration = DeviceSOCKS.configuration(for: .example, kind: .proxy)
    #expect(configuration.alias == "my-vps")
    #expect(configuration.port == 1089)
    #expect(configuration.workAlias == nil)
}

@Test func rdpConfigurationUsesExplicitTarget() {
    let configuration = DeviceSOCKS.configuration(for: .example, kind: .rdp)
    #expect(configuration.port == 13389)
    #expect(configuration.desktop?.host == "192.0.2.10")
    #expect(configuration.desktop?.port == 3389)
    #expect(configuration.alias == "my-vps")
}

@Test func rdpFileUsesLocalTunnelWithoutRemoteDesktopGateway() {
    let contents = RDPFile.contents(port: 13389)
    #expect(contents.contains("full address:s:127.0.0.1:13389"))
    #expect(contents.contains("gatewayprofileusagemethod:i:1"))
    #expect(contents.contains("gatewayusagemethod:i:0"))
    #expect(contents.contains("autoreconnection enabled:i:1"))
}

@Test func remoteVPNStartAndStopAreIndependentCommands() {
    let start = SSHCommands.startRemoteVPN(for: .example)
    let stop = SSHCommands.stopRemoteVPN(for: .example)
    #expect(start.last == "sudo -n /bin/systemctl start openvpn-client@client")
    #expect(stop.last == "sudo -n /bin/systemctl stop openvpn-client@client")
    #expect(!start.joined(separator: " ").contains("13389"))
    #expect(!start.joined(separator: " ").contains("rdp"))
}

@Test func desktopNeedsAnExactRouteViaVPN() {
    #expect(DeviceVPNSettings.hasDesktopRoute("destination: 192.0.2.10\ninterface: utun7", host: "192.0.2.10", interface: "utun7"))
    #expect(!DeviceVPNSettings.hasDesktopRoute("destination: 192.0.2.10\ninterface: utun4", host: "192.0.2.10", interface: "utun7"))
    #expect(!DeviceVPNSettings.hasDesktopRoute("destination: 8.0.0.0\ninterface: utun4", host: "192.0.2.10", interface: "utun7"))
    #expect(!DeviceVPNSettings.hasDesktopRoute("destination: 192.0.2.10\ninterface: en0", host: "192.0.2.10", interface: "utun7"))
}

@Test func managedApplicationsReceiveSelectedProxyWithoutShell() {
    let codex = ManagedApplication.supported.first(where: { $0.id == "codex" })!
    let environment = codex.proxyEnvironment(for: .example, base: [:])
    #expect(environment["ALL_PROXY"] == "socks5h://127.0.0.1:1089")
    #expect(environment["NO_PROXY"] == "localhost,127.0.0.1,::1,*.local")
    #expect(environment["HTTPS_PROXY"] == "http://127.0.0.1:11089")
    #expect(environment["http_proxy"] == environment["HTTPS_PROXY"])
    #expect(codex.launchArguments(for: .example) == ["--proxy-server=http://127.0.0.1:11089", "--disable-quic"])
    #expect(ManagedApplication.supported.map(\.id).contains("codex"))
    #expect(codex.bundleIdentifier == "com.openai.codex")
}

@Test func discordUsesTheSelectedProfilesBridgeOnce() throws {
    let entries = ManagedApplication.supported.filter { $0.id == "discord" }
    #expect(entries.count == 1)
    let discord = try #require(entries.first)
    #expect(discord.bundleIdentifier == "com.hnc.Discord")
    #expect(discord.supportsProxyRelaunch)
    var profile = ServerProfile.example
    profile.proxyPort = 12345
    profile.systemProxyPort = 22345
    let env = discord.proxyEnvironment(for: profile, base: [:])
    #expect(env["ALL_PROXY"] == "socks5h://127.0.0.1:12345")
    for key in ["HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy"] {
        #expect(env[key] == "http://127.0.0.1:22345")
    }
    #expect(discord.launchArguments(for: profile) == ["--proxy-server=http://127.0.0.1:22345", "--disable-quic"])
}

@Test func discordRelaunchRecognizesTheVersionedClientButNotItsHelpers() throws {
    let discord = try #require(ManagedApplication.supported.first { $0.id == "discord" })
    let client = URL.applicationSupportDirectory.appending(path: "discord/app-0.0.429/Discord.app")
    let helper = client.appending(path: "Contents/Frameworks/Discord Helper.app")
    #expect(discord.matchesRelaunchTarget(bundleID: "com.hnc.Discord", bundleURL: client))
    #expect(!discord.matchesRelaunchTarget(bundleID: "com.hnc.Discord.helper", bundleURL: client))
    #expect(!discord.matchesRelaunchTarget(bundleID: "com.hnc.Discord", bundleURL: helper))
    #expect(!discord.matchesRelaunchTarget(bundleID: "com.hnc.Discord", bundleURL: URL(filePath: "/tmp/Discord.app")))
}

@Test func riderUsesJetBrainsProxyConfiguration() {
    let rider = ManagedApplication.supported.first(where: { $0.id == "rider" })!
    let environment = rider.proxyEnvironment(
        for: .example,
        base: ["JAVA_TOOL_OPTIONS": "-Xmx2048m"]
    )
    #expect(rider.binaryPath == "/Applications/Rider.app/Contents/MacOS/rider")
    #expect(rider.bundleIdentifier == "com.jetbrains.rider")
    #expect(ManagedApplication.supported.first?.id == "rider")
    #expect(rider.launchArguments(for: .example).isEmpty)
    #expect(environment["ALL_PROXY"] == "socks5h://127.0.0.1:1089")
    #expect(
        environment["JAVA_TOOL_OPTIONS"]
            == "-Xmx2048m -DsocksProxyHost=127.0.0.1 -DsocksProxyPort=1089 -DsocksProxyVersion=5"
    )
}

@Test func warningStateKeepsRunningApplicationDisabled() {
    #expect(ConnectionState.warning("SOCKS5 выключен").isActive)
    #expect(ConnectionState.working("Проверка").isWorking)
    #expect(!ConnectionState.active("Включено").isWorking)
}

@Test func managedApplicationStateFollowsProcessAndProxy() {
    let closed = ManagedApplicationStateResolver.resolve(
        isRunning: false,
        launchedThroughProfile: true,
        proxyIsActive: true,
        profileName: "Example"
    )
    #expect(closed == .ready("Готово к запуску"))

    let disconnected = ManagedApplicationStateResolver.resolve(
        isRunning: true,
        launchedThroughProfile: true,
        proxyIsActive: false,
        profileName: "Example"
    )
    #expect(disconnected == .warning("Открыто, но SOCKS5 выключен"))

    let external = ManagedApplicationStateResolver.resolve(
        isRunning: true,
        launchedThroughProfile: false,
        proxyIsActive: true,
        profileName: "Example"
    )
    #expect(external == .active("Открыто вне PortGlide"))
}

@Test func parsesConnectRequestForHTTPBridge() throws {
    let request = try HTTPProxyRequest.parse(Data(
        "CONNECT gitlab.example:443 HTTP/1.1\r\nHost: gitlab.example:443\r\n\r\n".utf8
    ))
    #expect(request.targetHost == "gitlab.example")
    #expect(request.targetPort == 443)
    #expect(request.isConnect)
    #expect(request.upstreamPayload == nil)
}

@Test func rewritesAbsoluteHTTPRequestAndRemovesProxyCredentials() throws {
    let rawRequest =
        "GET http://192.0.2.10/default?view=1 HTTP/1.1\r\n"
            + "Host: 192.0.2.10\r\n"
            + "Proxy-Connection: keep-alive\r\n"
            + "Proxy-Authorization: Basic placeholder\r\n\r\n"
    let request = try HTTPProxyRequest.parse(Data(rawRequest.utf8))
    let payload = String(decoding: request.upstreamPayload ?? Data(), as: UTF8.self)
    #expect(request.targetHost == "192.0.2.10")
    #expect(request.targetPort == 80)
    #expect(!request.isConnect)
    #expect(payload.hasPrefix("GET /default?view=1 HTTP/1.1\r\n"))
    #expect(!payload.localizedCaseInsensitiveContains("proxy-authorization"))
    #expect(!payload.localizedCaseInsensitiveContains("proxy-connection"))
}

@Test func buildsDomainSOCKS5ConnectRequest() throws {
    let request = try SOCKS5Protocol.connectRequest(host: "gitlab.example", port: 443)
    #expect(Array(request.prefix(5)) == [0x05, 0x01, 0x00, 0x03, 14])
    #expect(Array(request.suffix(2)) == [0x01, 0xbb])
}

@Test func parsesSystemProxyConfiguration() throws {
    let output = """
    Enabled: No
    Server: 127.0.0.1
    Port: 7897
    Authenticated Proxy Enabled: 0
    """
    let endpoint = try ProxyEndpointConfiguration.parse(output)
    #expect(!endpoint.enabled)
    #expect(endpoint.server == "127.0.0.1")
    #expect(endpoint.port == 7897)
    #expect(!endpoint.authenticated)
}

@Test func resolvesActiveNetworkServiceByRouteInterface() {
    let route = """
       route to: default
    interface: en0
    """
    let services = """
    An asterisk (*) denotes that a network service is disabled.
    (1) Ethernet
    (Hardware Port: Ethernet, Device: en5)

    (2) Wi-Fi
    (Hardware Port: Wi-Fi, Device: en0)
    """
    let interface = NetworkServiceResolver.interfaceName(fromRouteOutput: route)
    #expect(interface == "en0")
    #expect(NetworkServiceResolver.serviceName(
        for: interface ?? "",
        serviceOrderOutput: services
    ) == "Wi-Fi")
}

@Test func systemProxyCommandsUseBridgeAndRestorePreviousValues() {
    let endpoint = ProxyEndpointConfiguration(
        enabled: false,
        server: "127.0.0.1",
        port: 7897,
        authenticated: false
    )
    let snapshot = NetworkProxySnapshot(
        networkService: "Wi-Fi",
        web: endpoint,
        secureWeb: endpoint,
        socks: endpoint,
        autoProxy: AutoProxyConfiguration(enabled: false, url: "http://127.0.0.1/pac"),
        autoDiscoveryEnabled: false,
        bypassDomains: ["127.0.0.1", "10.0.0.0/8"]
    )
    let enable = SystemProxyCommandBuilder.enable(networkService: "Wi-Fi", bridgePort: 11089)
    let restore = SystemProxyCommandBuilder.restore(snapshot)
    #expect(enable.contains("-setwebproxy 'Wi-Fi' 127.0.0.1 11089 off"))
    #expect(enable.contains("-setsecurewebproxy 'Wi-Fi' 127.0.0.1 11089 off"))
    #expect(!enable.contains("10.0.0.0/8"))
    #expect(restore.contains("-setwebproxy 'Wi-Fi' '127.0.0.1' 7897 off"))
    #expect(restore.contains("'10.0.0.0/8'"))
}

@Test func layoutKeepsUserOrderAndAddsNewInstalledApplicationsOnce() {
    #expect(InterfacePreferences.ordered(["rider", "codex", "code"], stored: "code,oldApp,codex,code")
            == ["code", "codex", "rider"])
    #expect(InterfacePreferences.names(in: "codex,claude") == ["codex", "claude"])
}

@MainActor
@Test func profileStoreRestoresCorruptPrimaryFromBackup() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let primary = directory.appendingPathComponent("profiles.json")
    let backup = directory.appendingPathComponent("profiles.backup.json")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    try Data("not-json".utf8).write(to: primary)
    let expected = ServerProfile(
        name: "Example VPS",
        flag: "🌐",
        sshAlias: "my-vps",
        proxyPort: 1089,
        rdpLocalPort: 13389,
        rdpTargetHost: "192.0.2.10"
    )
    try JSONEncoder().encode([expected]).write(to: backup)

    let store = ProfileStore(fileURL: primary, backupFileURL: backup)

    #expect(store.profiles == [expected])
    #expect(store.persistenceError != nil)
    #expect(try JSONDecoder().decode([ServerProfile].self, from: Data(contentsOf: primary)) == [expected])
    for file in [primary, backup] {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }
}
