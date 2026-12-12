import Foundation

struct DeviceVPNSettings: Codable, Hashable {
    let profileID: String
    let relayPort: Int
    var workHosts: [String]?
    var workAliases: [String: String]?

    static func hasDesktopRoute(_ output: String, host: String, interface: String) -> Bool {
        let fields = output.split(separator: "\n").compactMap { line -> (String, String)? in
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            return (
                parts[0].trimmingCharacters(in: .whitespaces),
                parts[1].trimmingCharacters(in: .whitespaces)
            )
        }
        let hasRoute = fields.contains { $0 == ("destination", host) }
        return hasRoute && fields.contains {
            $0.0 == "interface" && $0.1 == interface && $0.1.range(of: #"^utun[0-9]+$"#, options: .regularExpression) != nil
        }
    }
}

@MainActor
final class DeviceVPNConnection {
    private static let client = "/Applications/OpenVPN Connect/OpenVPN Connect.app/Contents/MacOS/OpenVPN Connect"
    private let runner = CommandRunner()
    private var relay: Process?
    private var lifetime: Pipe?
    private var statusReader: Task<Void, Never>?
    var interfaceChanged: ((UUID, String?) -> Void)?
    private(set) var desktopEnabled = false
    private var desktopFailed = false
    private(set) var nativeInterface: String? {
        didSet {
            if let owner, oldValue != nativeInterface { interfaceChanged?(owner, nativeInterface) }
        }
    }
    private var lastLoginRequest = Date.distantPast
    private(set) var activeProfile: ServerProfile?
    var owner: UUID? { activeProfile?.id }

    func isRunning(for profile: ServerProfile) -> Bool {
        owner == profile.id && relay?.isRunning == true
    }

    func start(_ profile: ServerProfile) async throws {
        guard let settings = profile.deviceVPN,
              let helper = Bundle.main.url(forResource: "portglide-vpn-relay", withExtension: nil),
              FileManager.default.isExecutableFile(atPath: Self.client) else {
            throw UserFacingError("Для подключения нужен OpenVPN Connect и модуль связи PortGlide.")
        }
        guard relay?.isRunning != true else { throw UserFacingError("Подключение уже запущено.") }
        let process = Process()
        let input = Pipe()
        let status = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-B", helper.path, "client", profile.sshAlias, String(settings.relayPort),
                             String(profile.rdpLocalPort), profile.rdpTargetHost, String(profile.rdpTargetPort), settings.profileID]
        process.standardInput = input
        process.standardOutput = status
        process.standardError = FileHandle.nullDevice
        try process.run()
        relay = process
        lifetime = input
        activeProfile = profile
        do {
            let ready = await Task.detached {
                status.fileHandleForReading.readData(ofLength: 6) == Data("READY\n".utf8)
            }.value
            guard ready && process.isRunning else {
                throw UserFacingError("Не удалось открыть канал через VPS. Проверьте SSH и доступность локальных портов.")
            }
            statusReader = Task { [weak self] in
                do {
                    for try await line in status.fileHandleForReading.bytes.lines {
                        guard let self, self.relay === process else { break }
                        if line.hasPrefix("UP ") { self.nativeInterface = String(line.dropFirst(3)) }
                        else if line == "DOWN" { self.nativeInterface = nil }
                        else if line == "RDP ON" { self.desktopEnabled = true }
                        else if line == "RDP OFF" { self.desktopEnabled = false }
                        else if line == "RDP ERROR" { self.desktopFailed = true }
                    }
                } catch { }
                if self?.relay === process {
                    self?.nativeInterface = nil
                    self?.desktopEnabled = false
                }
            }
            try await requestLogin(profile)
        } catch {
            if relay === process { closeRelay() }
            throw error
        }
    }

    func setDesktop(_ enabled: Bool, for profile: ServerProfile) async throws {
        guard isRunning(for: profile), let lifetime else {
            throw UserFacingError("Сначала подключите VPN.")
        }
        if desktopEnabled == enabled { return }
        desktopFailed = false
        try lifetime.fileHandleForWriting.write(contentsOf: Data((enabled ? "RDP ON\n" : "RDP OFF\n").utf8))
        for _ in 0..<30 {
            if desktopEnabled == enabled { return }
            if desktopFailed || !isRunning(for: profile) { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw UserFacingError("Не удалось переключить RDP. Проверьте локальный порт.")
    }

    func requestLogin(_ profile: ServerProfile) async throws {
        guard isRunning(for: profile), let settings = profile.deviceVPN else { return }
        guard !Self.nativeProfileIsSelected(settings.profileID),
              Date().timeIntervalSince(lastLoginRequest) >= 3 else { return }
        lastLoginRequest = Date()
        try await send("connect", settings: settings)
    }

    func stop(_ profile: ServerProfile) async throws {
        guard let settings = profile.deviceVPN, owner == profile.id else { return }
        defer { closeRelay() }
        // The native shortcut is global. Act only on the current managed profile.
        struct ListedProfile: Decodable { let id: String }
        if Self.nativeProfileIsSelected(settings.profileID),
           let list = try? await runner.run(Self.client, arguments: ["--list-profiles"]),
           let profiles = try? JSONDecoder().decode([ListedProfile].self, from: Data(list.output.utf8)),
           profiles.map(\.id) == [settings.profileID], Self.nativeProfileIsSelected(settings.profileID) {
            try await send("disconnect", settings: settings)
        }
    }

    func hasDesktopRoute(_ profile: ServerProfile) async -> Bool {
        guard isRunning(for: profile), let interface = nativeInterface else { return false }
        let route = try? await runner.run("/sbin/route", arguments: ["-n", "get", profile.rdpTargetHost])
        return isRunning(for: profile)
            && DeviceVPNSettings.hasDesktopRoute(route?.output ?? "", host: profile.rdpTargetHost, interface: interface)
    }

    private static func nativeProfileIsSelected(_ profileID: String) -> Bool {
        struct Config: Decodable {
            let root: String
            enum CodingKeys: String, CodingKey { case root = "persist:root" }
        }
        struct Root: Decodable { let status: String }
        struct Profile: Decodable { let id: String }
        struct Status: Decodable { let connectedProfile: Profile? }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/OpenVPN Connect/config.json")
        let decoder = JSONDecoder()
        guard let data = try? Data(contentsOf: url),
              let config = try? decoder.decode(Config.self, from: data),
              let root = try? decoder.decode(Root.self, from: Data(config.root.utf8)),
              let status = try? decoder.decode(Status.self, from: Data(root.status.utf8)) else { return false }
        return status.connectedProfile?.id == profileID
    }

    private func send(_ action: String, settings: DeviceVPNSettings) async throws {
        let result = try await runner.run(Self.client, arguments: ["--\(action)-shortcut=\(settings.profileID)"],
                                          requireSuccess: false)
        let response = try? JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any]
        guard result.status == 0, response?["error"] as? String == nil, response?["status"] as? String != "error" else {
            throw UserFacingError("OpenVPN Connect отклонил запрос. Проверьте профиль в приложении.")
        }
    }

    private func closeRelay() {
        lastLoginRequest = .distantPast
        statusReader?.cancel()
        statusReader = nil
        nativeInterface = nil
        desktopEnabled = false
        try? lifetime?.fileHandleForWriting.close()
        lifetime = nil
        if let relay, relay.isRunning { relay.terminate() }
        relay = nil
        activeProfile = nil
    }
}
