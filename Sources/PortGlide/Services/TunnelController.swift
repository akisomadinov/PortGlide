import AppKit
import Foundation

enum ConnectionState: Equatable {
    case idle
    case ready(String)
    case working(String)
    case active(String)
    case warning(String)
    case failed(String)

    var title: String {
        switch self {
        case .idle: return "Выключено"
        case let .ready(text), let .working(text), let .active(text),
             let .warning(text), let .failed(text): return text
        }
    }

    var isActive: Bool {
        switch self {
        case .active, .warning: return true
        default: return false
        }
    }

    var isWorking: Bool {
        if case .working = self { return true }
        return false
    }
}

struct ProfileConnectionState {
    var ssh: ConnectionState = .idle
    var proxy: ConnectionState = .idle
    var whatsApp: ConnectionState = .idle
    var systemProxy: ConnectionState = .idle
    var rdp: ConnectionState = .idle
    var remoteVPN: ConnectionState = .idle
    var localVPN: ConnectionState = .idle
}

enum ManagedApplicationStateResolver {
    static func resolve(
        isRunning: Bool,
        launchedThroughProfile: Bool,
        proxyIsActive: Bool,
        profileName: String
    ) -> ConnectionState {
        guard isRunning else { return .ready("Готово к запуску") }
        guard launchedThroughProfile else { return .active("Открыто вне PortGlide") }
        return proxyIsActive
            ? .active("Запущено через \(profileName)")
            : .warning("Открыто, но SOCKS5 выключен")
    }
}

@MainActor
final class TunnelController: ObservableObject {
    @Published private(set) var states: [ServerProfile.ID: ProfileConnectionState] = [:]
    @Published private(set) var applicationStates: [String: ConnectionState] = [:]

    @Published private(set) var whatsAppOwner: UUID?
    private let whatsAppProxy = WhatsAppProxy()
    private let discordVoice = DiscordVoice()
    private var whatsAppTunnelPID: Int32?
    private let whatsAppPreference = "whatsApp.enabledProfileID"
    private let runner = CommandRunner()
    private let credentialStore = VPNCredentialStore()
    private let deviceConnection = DeviceVPNConnection()
    private let systemProxyManager = SystemProxyManager()
    private let deviceSOCKS = DeviceSOCKS()
    private var launchedProcesses: [String: Process] = [:]
    private var pendingApplicationIDs = Set<String>()
    private var launchedApplications: [String: (profileID: ServerProfile.ID, instance: NSRunningApplication?)] = [:]

    init() {
        deviceConnection.interfaceChanged = { [weak self] id, interface in
            self?.deviceSOCKS.useInterface(interface, for: id)
        }
    }

    private func ownsProxy(_ pid: Int32, _ arguments: String, _ profile: ServerProfile) -> Bool {
        if profile.deviceVPN != nil { return deviceSOCKS.owns(pid, profile: profile) }
        return matchesTunnel(arguments, profile: profile, marker: "-D")
    }

    func state(for profile: ServerProfile) -> ProfileConnectionState {
        states[profile.id] ?? ProfileConnectionState()
    }

    func state(for application: ManagedApplication, profile: ServerProfile) -> ConnectionState {
        applicationStates[applicationKey(application, profile)] ?? .idle
    }

    func hasSystemProxySession(for profile: ServerProfile) -> Bool {
        systemProxyManager.hasSession(for: profile)
    }

    func isProfileInUse(_ profile: ServerProfile) -> Bool {
        hasSystemProxySession(for: profile) || managesVPN(profile) || whatsAppOwner == profile.id
    }

    func checkSSH(_ rawProfile: ServerProfile) async {
        await perform(rawProfile, keyPath: \.ssh, working: "Проверка SSH…") { profile in
            let config = try await self.runner.run("/usr/bin/ssh", arguments: SSHCommands.checkConfig(for: profile))
            guard !config.output.lowercased().contains("hostname \(profile.sshAlias.lowercased())") else {
                throw UserFacingError("SSH alias \(profile.sshAlias) не найден в ~/.ssh/config.")
            }
            _ = try await self.runner.run("/usr/bin/ssh", arguments: SSHCommands.checkAccess(for: profile))
            return .active("SSH доступен")
        }
    }

    func refresh(_ rawProfile: ServerProfile) async {
        await refreshConnectionStates(rawProfile)
        refreshApplicationStates(rawProfile)
    }

    func refreshConnectionStates(_ rawProfile: ServerProfile) async {
        guard let profile = try? rawProfile.validated() else { return }
        let proxyPID = await listenerPID(on: profile.proxyPort)
        if !state(for: profile).proxy.isWorking, let proxyPID {
            let arguments = await processArguments(pid: proxyPID)
            if profile.usesPrivateServerVPN && ownsProxy(proxyPID, arguments, profile) {
                try? await systemProxyManager.startLocalBridge(for: profile)
            }
            update(
                profile.id,
                \.proxy,
                ownsProxy(proxyPID, arguments, profile)
                    ? .active("Работает · PID \(proxyPID)")
                    : .failed("Порт занят другим процессом · PID \(proxyPID)")
            )
        } else if !state(for: profile).proxy.isWorking {
            update(profile.id, \.proxy, .idle)
        }
        if whatsAppOwner == profile.id, !state(for: profile).whatsApp.isWorking,
           !state(for: profile).proxy.isWorking,
           (!whatsAppProxy.isRunning || !state(for: profile).proxy.isActive || proxyPID != whatsAppTunnelPID) {
            stopWhatsApp(profile)
            update(profile.id, \.whatsApp, .failed("Соединение прервано. Включите прокси WhatsApp снова."))
        }
        if !state(for: profile).systemProxy.isWorking {
            let systemProxyState = await systemProxyManager.state(
                for: profile,
                socksIsActive: state(for: profile).proxy.isActive
            )
            update(profile.id, \.systemProxy, systemProxyState)
        }
        if profile.deviceVPN != nil {
            if !state(for: profile).localVPN.isWorking {
                if deviceConnection.isRunning(for: profile) {
                    update(profile.id, \.localVPN, deviceConnection.nativeInterface != nil ? .active("VPN подключён") : .ready("Ожидание OpenVPN Connect"))
                    if deviceConnection.desktopEnabled && !state(for: profile).rdp.isWorking {
                        let connected = await deviceConnection.hasDesktopRoute(profile)
                        update(profile.id, \.rdp, connected ? .active("127.0.0.1:\(profile.rdpLocalPort)") : .warning("Ожидание VPN"))
                    }
                } else if deviceConnection.owner == profile.id {
                    update(profile.id, \.localVPN, .failed("Связь с VPS прервалась. Подключитесь снова."))
                    update(profile.id, \.rdp, .idle)
                }
            }
            return
        }
        let rdpPID = await listenerPID(on: profile.rdpLocalPort)
        let remoteVPNIsActive = state(for: profile).remoteVPN.isWorking ? nil : await refreshRemoteVPN(profile)
        if !state(for: profile).rdp.isWorking, let rdpPID {
            let arguments = await processArguments(pid: rdpPID)
            if !matchesTunnel(arguments, profile: profile, marker: "-L") {
                update(profile.id, \.rdp, .failed("Порт занят другим процессом · PID \(rdpPID)"))
            } else if remoteVPNIsActive == false {
                update(profile.id, \.rdp, .warning("Туннель открыт, но OpenVPN выключен"))
            } else {
                update(profile.id, \.rdp, .active("Работает · PID \(rdpPID)"))
            }
        } else if !state(for: profile).rdp.isWorking {
            update(profile.id, \.rdp, .idle)
        }
    }

    func startProxy(_ rawProfile: ServerProfile) async {
        await perform(rawProfile, keyPath: \.proxy, working: "Запуск SOCKS5…") { profile in
            if let pid = await self.listenerPID(on: profile.proxyPort) {
                let args = await self.processArguments(pid: pid)
                guard self.ownsProxy(pid, args, profile) else {
                    throw UserFacingError("Порт \(profile.proxyPort) занят другим процессом PID \(pid).")
                }
                try await self.systemProxyManager.startLocalBridge(for: profile)
                return .active("Уже работает · PID \(pid)")
            }
            let process: Process
            if profile.deviceVPN != nil {
                let interface = self.deviceConnection.owner == profile.id ? self.deviceConnection.nativeInterface : nil
                process = try self.deviceSOCKS.launch(profile, interface: interface)
            } else {
                process = try self.runner.launch("/usr/bin/ssh", arguments: SSHCommands.proxy(for: profile))
            }
            self.launchedProcesses[self.processKey(profile, "proxy")] = process
            let pid = try await self.waitForPort(profile.proxyPort, process: process, attempts: profile.deviceVPN == nil ? 30 : 65)
            let arguments = await self.processArguments(pid: pid)
            guard self.ownsProxy(pid, arguments, profile) else { throw UserFacingError("Порт SOCKS5 уже занят.") }
            do { try await self.systemProxyManager.startLocalBridge(for: profile) }
            catch { return .warning("SOCKS5 работает. HTTP-порт \(profile.systemProxyPort) недоступен.") }
            return .active("127.0.0.1:\(profile.proxyPort) · PID \(pid)")
        }
    }

    func stopProxy(_ rawProfile: ServerProfile) async {
        guard !state(for: rawProfile).whatsApp.isWorking else { return }
        if whatsAppOwner == rawProfile.id { stopWhatsApp(rawProfile) }
        if discordVoice.owner == rawProfile.id { discordVoice.stop() }
        if systemProxyManager.hasSession(for: rawProfile) {
            await stopSystemProxy(rawProfile)
            guard !systemProxyManager.hasSession(for: rawProfile) else { return }
        }
        if rawProfile.deviceVPN != nil {
            await perform(rawProfile, keyPath: \.proxy, working: "Отключение прокси…") { profile in
                try await self.deviceSOCKS.stop(profile)
                self.systemProxyManager.stopLocalBridge()
                self.launchedProcesses.removeValue(forKey: self.processKey(profile, "proxy"))
                return .idle
            }
            return
        }
        await stop(rawProfile, kind: "proxy", keyPath: \.proxy, port: rawProfile.proxyPort, marker: "-D")
        if await listenerPID(on: rawProfile.proxyPort) == nil { systemProxyManager.stopLocalBridge() }
    }

    func restoreWhatsApp(in profiles: [ServerProfile]) async {
        guard let id = UserDefaults.standard.string(forKey: whatsAppPreference),
              let profile = profiles.first(where: { $0.id.uuidString == id }),
              whatsAppOwner == nil else { return }
        await startWhatsApp(profile)
    }

    func startWhatsApp(_ rawProfile: ServerProfile) async {
        guard whatsAppOwner == nil, !state(for: rawProfile).proxy.isWorking else { return }
        whatsAppOwner = rawProfile.id
        await perform(rawProfile, keyPath: \.whatsApp, working: "Запуск прокси WhatsApp…") { profile in
            try WhatsAppChannel.validatePorts(for: profile)
            for channel in WhatsAppChannel.allCases {
                guard await self.listenerPID(on: channel.rawValue) == nil else {
                    throw UserFacingError("Локальный порт \(channel.rawValue) занят. Освободите его и повторите.")
                }
            }
            if await self.listenerPID(on: profile.proxyPort) == nil {
                await self.startProxy(profile)
            }
            guard let pid = await self.listenerPID(on: profile.proxyPort),
                  self.ownsProxy(pid, await self.processArguments(pid: pid), profile) else {
                throw UserFacingError("Не удалось подтвердить SOCKS5 выбранного профиля.")
            }
            self.whatsAppTunnelPID = pid
            try await self.whatsAppProxy.start(socksPort: profile.proxyPort) { [weak self] in
                guard let self, self.whatsAppOwner == profile.id, self.whatsAppTunnelPID == pid,
                      await self.listenerPID(on: profile.proxyPort) == pid else { return false }
                let args = await self.processArguments(pid: pid)
                return self.ownsProxy(pid, args, profile)
            }
            UserDefaults.standard.set(profile.id.uuidString, forKey: self.whatsAppPreference)
            return .active("Прокси работает")
        }
        if !state(for: rawProfile).whatsApp.isActive {
            whatsAppOwner = nil
            whatsAppTunnelPID = nil
            UserDefaults.standard.removeObject(forKey: whatsAppPreference)
        }
    }

    func stopWhatsApp(_ profile: ServerProfile) {
        guard whatsAppOwner == profile.id, !state(for: profile).whatsApp.isWorking else { return }
        whatsAppProxy.stop()
        whatsAppTunnelPID = nil
        whatsAppOwner = nil
        UserDefaults.standard.removeObject(forKey: whatsAppPreference)
        update(profile.id, \.whatsApp, .idle)
    }

    func startSystemProxy(_ rawProfile: ServerProfile) async {
        update(rawProfile.id, \.systemProxy, .working("Включение системного proxy…"))
        do {
            let profile = try rawProfile.validated()
            if await listenerPID(on: profile.proxyPort) == nil {
                await startProxy(profile)
            }
            guard let pid = await listenerPID(on: profile.proxyPort) else {
                throw UserFacingError("SOCKS5 не запустился. Проверьте SSH и повторите.")
            }
            let arguments = await processArguments(pid: pid)
            guard ownsProxy(pid, arguments, profile) else {
                throw UserFacingError("Порт \(profile.proxyPort) занят не туннелем выбранной страны.")
            }
            try await systemProxyManager.enable(for: profile)
            update(profile.id, \.systemProxy, .active("Системный proxy включён"))
        } catch {
            update(rawProfile.id, \.systemProxy, .failed(error.localizedDescription))
        }
    }

    func stopSystemProxy(_ rawProfile: ServerProfile) async {
        update(rawProfile.id, \.systemProxy, .working("Восстановление настроек macOS…"))
        do {
            let profile = try rawProfile.validated()
            try await systemProxyManager.disable(for: profile, keepBridge: state(for: profile).proxy.isActive)
            update(profile.id, \.systemProxy, .idle)
        } catch {
            update(rawProfile.id, \.systemProxy, .failed(error.localizedDescription))
        }
    }

    func startRDP(_ rawProfile: ServerProfile) async {
        await perform(rawProfile, keyPath: \.rdp, working: "Запуск RDP-туннеля…") { profile in
            if profile.usesPrivateServerVPN { try await self.ensureServerVPN(profile) }
            let remoteCheck = try await self.runner.run(
                "/usr/bin/ssh",
                arguments: SSHCommands.checkRemoteRDP(for: profile),
                requireSuccess: false
            )
            guard remoteCheck.status == 0 else {
                throw UserFacingError(
                    "RDP-компьютер недоступен через VPS. Включите OpenVPN и дождитесь статуса «Включено», затем повторите."
                )
            }

            if let pid = await self.listenerPID(on: profile.rdpLocalPort) {
                let args = await self.processArguments(pid: pid)
                guard self.matchesTunnel(args, profile: profile, marker: "-L") else {
                    throw UserFacingError("Порт \(profile.rdpLocalPort) занят другим процессом PID \(pid).")
                }
            } else {
                let process = try self.runner.launch("/usr/bin/ssh", arguments: SSHCommands.rdp(for: profile))
                self.launchedProcesses[self.processKey(profile, "rdp")] = process
                _ = try await self.waitForPort(profile.rdpLocalPort, process: process)
            }
            let pid = await self.listenerPID(on: profile.rdpLocalPort)
            return .active("127.0.0.1:\(profile.rdpLocalPort) · PID \(pid ?? 0)")
        }
    }

    func stopRDP(_ rawProfile: ServerProfile) async {
        await stop(rawProfile, kind: "rdp", keyPath: \.rdp, port: rawProfile.rdpLocalPort, marker: "-L")
    }

    func startRemoteVPN(_ rawProfile: ServerProfile) async {
        await perform(rawProfile, keyPath: \.remoteVPN, working: "Включение OpenVPN…") { profile in
            try self.requireRemoteVPNService(profile)
            if profile.usesPrivateServerVPN {
                try await self.ensureServerVPN(profile)
                return .active("Включено на \(profile.name)")
            }
            do {
                _ = try await self.runner.run("/usr/bin/ssh", arguments: SSHCommands.startRemoteVPN(for: profile))
            } catch {
                throw self.friendlyVPNError(error, profile: profile)
            }
            try await Task.sleep(nanoseconds: 700_000_000)
            let result = try await self.runner.run(
                "/usr/bin/ssh",
                arguments: SSHCommands.remoteVPNStatus(for: profile),
                requireSuccess: false
            )
            guard result.status == 0 else {
                throw UserFacingError("OpenVPN не перешёл в active. Проверьте systemctl status \(profile.remoteVPNService) на VPS.")
            }
            return .active("Включено на \(profile.name)")
        }
    }

    func stopRemoteVPN(_ rawProfile: ServerProfile) async {
        await perform(rawProfile, keyPath: \.remoteVPN, working: "Выключение OpenVPN…") { profile in
            try self.requireRemoteVPNService(profile)
            do {
                _ = try await self.runner.run("/usr/bin/ssh", arguments: SSHCommands.stopRemoteVPN(for: profile))
            } catch {
                throw self.friendlyVPNError(error, profile: profile)
            }
            return .idle
        }
    }

    var activeDeviceProfile: ServerProfile? { deviceConnection.activeProfile }

    func storedVPNCredentials(for profile: ServerProfile) -> VPNCredentials? {
        try? credentialStore.load(profileID: profile.id)
    }

    func needsServerPassword(_ profile: ServerProfile) async -> Bool {
        guard profile.usesPrivateServerVPN, storedVPNCredentials(for: profile) == nil else { return false }
        return (try? await serverVPNIsActive(profile)) == false
    }

    private func serverVPNIsActive(_ profile: ServerProfile) async throws -> Bool {
        let current = try await runner.run("/usr/bin/ssh", arguments: SSHCommands.remoteVPNStatus(for: profile), requireSuccess: false)
        switch current.status {
        case 0: return true
        case 1: return false
        case 255: throw UserFacingError("VPS недоступен по SSH. Проверьте сеть и ключ этого Mac.")
        default: throw UserFacingError("Не удалось проверить службу VPN на VPS.")
        }
    }

    private func ensureServerVPN(_ profile: ServerProfile) async throws {
        if try await serverVPNIsActive(profile) { return }
        guard let credentials = try credentialStore.load(profileID: profile.id) else {
            throw UserFacingError("Введите текущий пароль в «Обновить пароль».")
        }
        try await sendServerVPN(.start, profile: profile, credentials: credentials)
    }

    private func sendServerVPN(_ action: SSHCommands.CredentialAction, profile: ServerProfile, credentials: VPNCredentials) async throws {
        let preflight = try await runner.run("/usr/bin/ssh", arguments: SSHCommands.vpnPreflight(for: profile), requireSuccess: false)
        guard preflight.status == 0 else {
            throw UserFacingError("Не удалось подтвердить защищённую среду VPN на VPS. Данные не отправлены.")
        }
        let identity = try RemoteVPNIdentity(profile: profile, credentials: credentials)
        let result = try await runner.run("/usr/bin/ssh", arguments: SSHCommands.sendVPNCredentials(action, for: profile),
                                          requireSuccess: false, input: try JSONEncoder().encode(identity))
        switch result.status {
        case 0: return
        case 2: throw UserFacingError("VPS отклонил формат данных VPN. Проверьте профиль и логин.")
        case 3: throw UserFacingError("На VPS недоступно защищённое хранилище в оперативной памяти.")
        case 4: throw UserFacingError("VPN не подключился. Проверьте текущий пароль и доступность шлюза.")
        default: throw UserFacingError("Не удалось передать данные VPN через SSH. Проверьте соединение с VPS.")
        }
    }

    func updateServerPassword(_ profile: ServerProfile, username: String, password: String) async throws {
        let name = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !password.isEmpty, name.utf8.count <= 256, password.utf8.count <= 1024,
              !(name + password).unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw UserFacingError("Введите логин и пароль без переносов строк.")
        }
        let validated = try profile.validated()
        guard validated.usesPrivateServerVPN else { throw UserFacingError("Серверный VPN не настроен.") }
        let credentials = VPNCredentials(username: name, password: password)
        update(profile.id, \.remoteVPN, .working("Проверка нового пароля…"))
        do {
            try await sendServerVPN(.update, profile: validated, credentials: credentials)
            update(profile.id, \.remoteVPN, .active("VPN подключён"))
        } catch {
            update(profile.id, \.remoteVPN, .failed(error.localizedDescription))
            throw error
        }
        do { try credentialStore.save(credentials, profileID: profile.id) }
        catch { throw UserFacingError("VPN подключён. Связка ключей не сохранила пароль на Mac.") }
    }

    func managesDesktop(_ profile: ServerProfile) -> Bool {
        deviceConnection.isRunning(for: profile) && deviceConnection.desktopEnabled
    }

    func toggleDeviceDesktop(_ profile: ServerProfile) async {
        let enabled = !managesDesktop(profile)
        await perform(profile, keyPath: \.rdp, working: "Переключение RDP…") { valid in
            try await self.deviceConnection.setDesktop(enabled, for: valid)
            guard enabled else { return .idle }
            return await self.deviceConnection.hasDesktopRoute(valid)
                ? .active("127.0.0.1:\(valid.rdpLocalPort)") : .warning("Ожидание VPN")
        }
    }

    func managesVPN(_ profile: ServerProfile) -> Bool {
        deviceConnection.isRunning(for: profile)
    }

    func startDeviceVPN(_ profile: ServerProfile) async {
        await perform(profile, keyPath: \.localVPN, working: "Подключение к VPS…") { valid in
            try await self.deviceConnection.start(valid)
            return .ready("Введите пароль в OpenVPN Connect")
        }
    }

    func stopDeviceVPN(_ profile: ServerProfile) async {
        await perform(profile, keyPath: \.localVPN, working: "Отключение…") { valid in
            try await self.deviceConnection.stop(valid)
            return .idle
        }
        update(profile.id, \.rdp, .idle)
    }

    func openRDPClient(_ rawProfile: ServerProfile) async {
        update(rawProfile.id, \.rdp, .working("Проверка RDP-подключения…"))
        do {
            let profile = try rawProfile.validated()
            guard profile.deviceVPN == nil else { return }
            guard let pid = await listenerPID(on: profile.rdpLocalPort) else {
                throw UserFacingError("RDP-туннель выключен. Сначала нажмите «Включить».")
            }
            let arguments = await processArguments(pid: pid)
            guard matchesTunnel(arguments, profile: profile, marker: "-L") else {
                throw UserFacingError("Локальный RDP-порт занят другим процессом PID \(pid).")
            }
            let remoteCheck = try await runner.run(
                "/usr/bin/ssh",
                arguments: SSHCommands.checkRemoteRDP(for: profile),
                requireSuccess: false
            )
            guard remoteCheck.status == 0 else {
                throw UserFacingError(
                    "Связь с RDP-компьютером потеряна. Включите OpenVPN и повторно включите RDP-туннель."
                )
            }
            try openRDP(profile)
            update(profile.id, \.rdp, .active("Открыт RDP · PID \(pid)"))
        } catch {
            update(rawProfile.id, \.rdp, .failed(error.localizedDescription))
        }
    }

    func openLocalVPN(_ rawProfile: ServerProfile) async {
        await perform(rawProfile, keyPath: \.localVPN, working: "Открытие VPN-клиента…") { profile in
            guard !profile.vpnConfigPath.isEmpty else {
                throw UserFacingError("Сначала выберите .ovpn файл в настройках профиля.")
            }
            let url = URL(fileURLWithPath: profile.vpnConfigPath)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw UserFacingError("VPN-файл не найден: \(url.path)")
            }
            guard NSWorkspace.shared.open(url) else {
                throw UserFacingError("macOS не нашла приложение для открытия .ovpn. Установите VPN-клиент.")
            }
            return .active("Профиль передан VPN-клиенту")
        }
    }

    func launch(_ application: ManagedApplication, through rawProfile: ServerProfile) async {
        guard pendingApplicationIDs.insert(application.id).inserted else { return }
        defer { pendingApplicationIDs.remove(application.id) }
        await openApplication(application, through: rawProfile)
    }

    private func openApplication(_ application: ManagedApplication, through rawProfile: ServerProfile) async {
        let key = applicationKey(application, rawProfile)
        applicationStates[key] = .working("Запуск через proxy…")
        do {
            let profile = try rawProfile.validated()
            guard let binaryPath = application.resolvedBinaryPath else {
                throw UserFacingError("\(application.name) не найден в папке /Applications.")
            }
            if application.supportsProxyRelaunch, await listenerPID(on: profile.proxyPort) == nil {
                await startProxy(profile)
            }
            guard let pid = await listenerPID(on: profile.proxyPort) else {
                throw UserFacingError("Сначала включите SOCKS5 Proxy для страны \(profile.name).")
            }
            let tunnelArguments = await processArguments(pid: pid)
            guard ownsProxy(pid, tunnelArguments, profile) else {
                throw UserFacingError("Порт \(profile.proxyPort) занят не туннелем выбранной страны.")
            }
            if application.supportsProxyRelaunch {
                try await systemProxyManager.startLocalBridge(for: profile)
            }
            guard !isApplicationRunning(application) else {
                refreshRunningApplication(application, profile: profile)
                return
            }
            if application.supportsProxyRelaunch, let bundle = application.resolvedApplicationBundlePath {
                let config = NSWorkspace.OpenConfiguration()
                config.createsNewApplicationInstance = false
                config.environment = application.proxyEnvironment(for: profile, base: [:])
                config.arguments = application.launchArguments(for: profile)
                let instance = try await NSWorkspace.shared.openApplication(
                    at: URL(fileURLWithPath: bundle), configuration: config
                )
                didOpen(application, instance: instance, profile: profile)
                return
            }
            let process = try runner.launch(
                binaryPath,
                arguments: application.launchArguments(for: profile),
                environment: application.proxyEnvironment(for: profile)
            )
            launchedProcesses["app:\(application.id)"] = process
            launchedApplications[application.id] = (profile.id, nil)
            applicationStates[key] = .active("Запущено через \(profile.name)")
        } catch {
            applicationStates[key] = .failed(error.localizedDescription)
        }
    }

    private func didOpen(_ application: ManagedApplication, instance: NSRunningApplication, profile: ServerProfile) {
        launchedApplications[application.id] = (profile.id, instance)
        let key = applicationKey(application, profile)
        if application.id == "discord" {
            discordVoice.onChange = { [weak self] in
                guard let self else { return }
                self.applicationStates[key] = self.discordVoice.status
            }
            discordVoice.start(for: profile, instance: instance)
        } else {
            applicationStates[key] = .active("Запущено через \(profile.name)")
        }
    }

    // The launcher can report PID -1 on macOS. Match the single main client,
    // never an Electron helper, before attaching voice to a running proxy session.
    private func alreadyProxiedDiscord(_ application: ManagedApplication, profile: ServerProfile) async -> Bool {
        guard application.id == "discord",
              let result = try? await runner.run("/usr/bin/pgrep", arguments: ["-x", "Discord"]),
              let pid = Int32(result.output.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 else {
            return false
        }
        let args = try? await runner.run("/bin/ps", arguments: ["-ww", "-p", String(pid), "-o", "args="])
        guard let command = args?.output, let flag = application.launchArguments(for: profile).first else { return false }
        return command.contains("/Discord.app/Contents/MacOS/Discord ")
            && command.split(whereSeparator: \.isWhitespace).contains(Substring(flag))
    }

    private func launchedThroughProfile(_ application: ManagedApplication, _ profile: ServerProfile) -> Bool {
        guard let launch = launchedApplications[application.id], launch.profileID == profile.id else { return false }
        // A quit and a Dock launch can both happen between status refreshes.
        return launch.instance?.isTerminated != true
    }

    func canRelaunch(_ application: ManagedApplication, profile: ServerProfile) -> Bool {
        guard application.supportsProxyRelaunch, !pendingApplicationIDs.contains(application.id),
              isApplicationRunning(application) else { return false }
        if !launchedThroughProfile(application, profile) { return true }
        guard application.id == "discord" else { return false }
        if case .warning = discordVoice.status { return true }
        return discordVoice.owner != profile.id
    }

    func relaunch(_ application: ManagedApplication, through profile: ServerProfile) async {
        guard canRelaunch(application, profile: profile) else { return }
        let key = applicationKey(application, profile)
        guard let running = NSWorkspace.shared.runningApplications.first(where: {
            application.matchesRelaunchTarget(bundleID: $0.bundleIdentifier, bundleURL: $0.bundleURL)
        }) else {
            applicationStates[key] = .warning("Закройте \(application.displayName) и повторите запуск.")
            return
        }
        pendingApplicationIDs.insert(application.id)
        defer { pendingApplicationIDs.remove(application.id) }
        applicationStates[key] = .working("Проверка прокси…")
        if await listenerPID(on: profile.proxyPort) == nil { await startProxy(profile) }
        guard let pid = await listenerPID(on: profile.proxyPort),
              ownsProxy(pid, await processArguments(pid: pid), profile) else {
            applicationStates[key] = .failed("Прокси пока недоступен.")
            return
        }
        do { try await systemProxyManager.startLocalBridge(for: profile) }
        catch { applicationStates[key] = .failed("Локальный HTTP-прокси недоступен."); return }
        if application.id == "discord" {
            let proxied = await alreadyProxiedDiscord(application, profile: profile)
            if !running.isTerminated && (proxied || launchedThroughProfile(application, profile)) {
                didOpen(application, instance: running, profile: profile)
                return
            }
        }
        applicationStates[key] = .working("Ожидание выхода из приложения…")
        guard running.terminate() else {
            applicationStates[key] = .failed("Приложение отклонило запрос на выход.")
            return
        }
        for _ in 0..<120 {
            if running.isTerminated { await openApplication(application, through: profile); return }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        applicationStates[key] = .warning("Завершите приложение после сохранения работы.")
    }

    private func perform(
        _ rawProfile: ServerProfile,
        keyPath: WritableKeyPath<ProfileConnectionState, ConnectionState>,
        working: String,
        operation: (ServerProfile) async throws -> ConnectionState
    ) async {
        update(rawProfile.id, keyPath, .working(working))
        do {
            let profile = try rawProfile.validated()
            update(profile.id, keyPath, try await operation(profile))
        } catch {
            update(rawProfile.id, keyPath, .failed(error.localizedDescription))
        }
    }

    private func stop(
        _ rawProfile: ServerProfile,
        kind: String,
        keyPath: WritableKeyPath<ProfileConnectionState, ConnectionState>,
        port: Int,
        marker: String
    ) async {
        await perform(rawProfile, keyPath: keyPath, working: "Остановка…") { profile in
            guard let pid = await self.listenerPID(on: port) else { return .idle }
            let arguments = await self.processArguments(pid: pid)
            guard self.matchesTunnel(arguments, profile: profile, marker: marker) else {
                throw UserFacingError("Порт \(port) занят чужим процессом PID \(pid). Приложение не будет его останавливать.")
            }
            _ = try await self.runner.run("/bin/kill", arguments: [String(pid)])
            self.launchedProcesses.removeValue(forKey: self.processKey(profile, kind))
            return .idle
        }
    }

    private func listenerPID(on port: Int) async -> Int32? {
        let result = try? await runner.run(
            "/usr/sbin/lsof",
            arguments: ["-nP", "-tiTCP:\(port)", "-sTCP:LISTEN"],
            requireSuccess: false
        )
        guard let first = result?.output.split(whereSeparator: \.isNewline).first else { return nil }
        return Int32(first.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func processArguments(pid: Int32) async -> String {
        let result = try? await runner.run(
            "/bin/ps",
            arguments: ["-p", String(pid), "-o", "args="],
            requireSuccess: false
        )
        return result?.output ?? ""
    }

    private func isApplicationRunning(_ application: ManagedApplication) -> Bool {
        for bundleIdentifier in application.allBundleIdentifiers {
            if !NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty {
                return true
            }
        }

        return NSWorkspace.shared.runningApplications.contains { running in
            guard let executableName = running.executableURL?.lastPathComponent else { return false }
            return application.allProcessNames.contains(executableName)
        }
    }

    private func waitForPort(_ port: Int, process: Process, attempts: Int = 30) async throws -> Int32 {
        for _ in 0..<attempts {
            if let pid = await listenerPID(on: port) { return pid }
            if !process.isRunning {
                throw UserFacingError("SSH завершился до открытия порта \(port). Проверьте alias, ключ и сеть.")
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        process.terminate()
        throw UserFacingError("SSH не открыл локальный порт \(port) за отведённое время.")
    }

    private func openRDP(_ profile: ServerProfile) throws {
        let text = RDPFile.contents(port: profile.rdpLocalPort)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("portglide-\(profile.id.uuidString).rdp")
        try text.write(to: file, atomically: true, encoding: .utf8)
        guard NSWorkspace.shared.open(file) else {
            throw UserFacingError("Не удалось открыть RDP-клиент. Установите Windows App или Microsoft Remote Desktop.")
        }
    }

    private func processKey(_ profile: ServerProfile, _ kind: String) -> String {
        "\(profile.id.uuidString):\(kind)"
    }

    @discardableResult
    private func refreshRemoteVPN(_ profile: ServerProfile) async -> Bool {
        if profile.usesPrivateServerVPN {
            do {
                let active = try await serverVPNIsActive(profile)
                update(profile.id, \.remoteVPN, active ? .active("Включено на \(profile.name)") : .idle)
                return active
            } catch {
                update(profile.id, \.remoteVPN, .failed(error.localizedDescription))
                return false
            }
        }
        guard !profile.remoteVPNService.isEmpty else {
            update(profile.id, \.remoteVPN, .failed("Сервис не настроен"))
            return false
        }
        let result = try? await runner.run(
            "/usr/bin/ssh",
            arguments: SSHCommands.remoteVPNStatus(for: profile),
            requireSuccess: false
        )
        if result?.status == 0 {
            update(profile.id, \.remoteVPN, .active("Включено на \(profile.name)"))
            return true
        } else {
            update(profile.id, \.remoteVPN, .idle)
            return false
        }
    }

    private func requireRemoteVPNService(_ profile: ServerProfile) throws {
        guard !profile.remoteVPNService.isEmpty else {
            throw UserFacingError("Укажите Remote OpenVPN service в настройках страны.")
        }
    }

    private func friendlyVPNError(_ error: Error, profile: ServerProfile) -> Error {
        let text = error.localizedDescription.lowercased()
        if text.contains("password") || text.contains("sudo") || text.contains("not permitted") {
            return UserFacingError(
                "VPS не разрешил управление OpenVPN без пароля. Настройте ограниченный sudo -n для systemctl start/stop \(profile.remoteVPNService). Пароль приложение не запрашивает и не хранит."
            )
        }
        return error
    }

    func refreshApplicationStates(_ rawProfile: ServerProfile) {
        guard let profile = try? rawProfile.validated() else { return }
        for application in ManagedApplication.installed where !pendingApplicationIDs.contains(application.id) {
            let key = applicationKey(application, profile)
            guard isApplicationRunning(application) else {
                launchedProcesses.removeValue(forKey: "app:\(application.id)")
                launchedApplications.removeValue(forKey: application.id)
                if application.id == "discord" { discordVoice.stop() }
                applicationStates[key] = ManagedApplicationStateResolver.resolve(
                    isRunning: false,
                    launchedThroughProfile: false,
                    proxyIsActive: false,
                    profileName: profile.name
                )
                continue
            }

            refreshRunningApplication(application, profile: profile)
        }
    }

    private func refreshRunningApplication(_ application: ManagedApplication, profile: ServerProfile) {
        if application.id == "discord", launchedThroughProfile(application, profile), state(for: profile).proxy.isActive {
            applicationStates[applicationKey(application, profile)] = discordVoice.owner == profile.id
                ? discordVoice.status : .warning("Чат через прокси · Голос не подключён")
            return
        }
        applicationStates[applicationKey(application, profile)] = ManagedApplicationStateResolver.resolve(
            isRunning: true,
            launchedThroughProfile: launchedThroughProfile(application, profile),
            proxyIsActive: state(for: profile).proxy.isActive,
            profileName: profile.name
        )
    }

    private func applicationKey(_ application: ManagedApplication, _ profile: ServerProfile) -> String {
        "\(profile.id.uuidString):\(application.id)"
    }

    private func matchesTunnel(_ arguments: String, profile: ServerProfile, marker: String) -> Bool {
        let endpoint = marker == "-D"
            ? "127.0.0.1:\(profile.proxyPort)"
            : "127.0.0.1:\(profile.rdpLocalPort):\(profile.rdpTargetHost):\(profile.rdpTargetPort)"
        let words = arguments.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let executable = words.first, URL(fileURLWithPath: executable).lastPathComponent == "ssh",
              let markerIndex = words.firstIndex(of: marker), markerIndex + 1 < words.count else { return false }
        let alias = marker == "-D" ? profile.personalProxySSHAlias : profile.sshAlias
        return words[markerIndex + 1] == endpoint && words.last == alias
    }

    private func update(
        _ id: ServerProfile.ID,
        _ keyPath: WritableKeyPath<ProfileConnectionState, ConnectionState>,
        _ value: ConnectionState
    ) {
        var state = states[id] ?? ProfileConnectionState()
        state[keyPath: keyPath] = value
        states[id] = state
    }
}

struct UserFacingError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
