import Foundation

/// Every listener belongs to a child process and a specific profile snapshot.
@MainActor
final class DeviceSOCKS {
    enum Kind: String { case proxy, rdp }

    private struct Key: Hashable { let profileID: UUID; let kind: Kind }
    private struct Session { let process: Process; let control: Pipe; let profile: ServerProfile }
    struct Configuration: Encodable {
        struct Desktop: Encodable { let host: String; let port: Int }
        let alias: String
        let port: Int
        var workAlias: String?
        var profileID: String?
        var hosts: [String] = []
        var desktop: Desktop?
        var approvalScope: String?
    }
    private var sessions: [Key: Session] = [:]

    func owns(_ pid: Int32, profile: ServerProfile, kind: Kind = .proxy) -> Bool {
        guard let session = sessions[Key(profileID: profile.id, kind: kind)] else { return false }
        return session.profile == profile && session.process.isRunning && session.process.processIdentifier == pid
    }

    func process(for profile: ServerProfile, kind: Kind = .proxy) -> Process? {
        guard let session = sessions[Key(profileID: profile.id, kind: kind)], session.profile == profile,
              session.process.isRunning else { return nil }
        return session.process
    }

    func isRunning(_ profile: ServerProfile) -> Bool {
        sessions.contains { $0.key.profileID == profile.id && $0.value.process.isRunning }
    }

    nonisolated static func configuration(for profile: ServerProfile, kind: Kind) -> Configuration {
        var config: Configuration
        if kind == .rdp {
            config = Configuration(alias: profile.sshAlias, port: profile.rdpLocalPort,
                                   desktop: .init(host: profile.rdpTargetHost, port: profile.rdpTargetPort))
        } else {
            config = Configuration(alias: profile.personalProxySSHAlias, port: profile.proxyPort)
            if let settings = profile.deviceVPN {
                config.profileID = settings.profileID
                config.hosts = Set((settings.workHosts ?? []) + [profile.rdpTargetHost]).sorted()
                    + (settings.workAliases ?? [:]).map { "\($0.key)=\($0.value)" }.sorted()
            } else if profile.personalProxySSHAlias != profile.sshAlias {
                config.workAlias = profile.sshAlias
                config.hosts = Set((profile.serverWorkHosts ?? []) + [profile.rdpTargetHost]).sorted()
            }
        }
        config.approvalScope = "\(kind.rawValue):\(profile.id.uuidString.lowercased())"
        return config
    }

    func launch(_ profile: ServerProfile, interface: String?, kind: Kind = .proxy) throws -> Process {
        guard let helper = Bundle.main.url(forResource: "portglide-proxy", withExtension: nil) else {
            throw UserFacingError("Не найден модуль SSH-прокси.")
        }
        let key = Key(profileID: profile.id, kind: kind)
        guard sessions[key]?.process.isRunning != true else { throw UserFacingError("Соединение уже запускается.") }
        let config = Self.configuration(for: profile, kind: kind)
        let child = Process()
        let pipe = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        let payload = try JSONEncoder().encode(config)
        guard payload.count <= 128 * 1024 else { throw UserFacingError("Слишком большой профиль прокси.") }
        var size = UInt32(payload.count).bigEndian
        var input = withUnsafeBytes(of: &size) { Data($0) }
        input.append(payload)
        child.arguments = ["-E", "-s", "-B", helper.path]
        child.standardInput = pipe
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        do { try pipe.fileHandleForWriting.write(contentsOf: input) }
        catch { try? pipe.fileHandleForWriting.close(); if child.isRunning { child.terminate() }; throw error }
        sessions[key] = Session(process: child, control: pipe, profile: profile)
        if kind == .proxy && profile.deviceVPN != nil { useInterface(interface, for: profile.id) }
        return child
    }

    func useInterface(_ interface: String?, for id: UUID) {
        guard let session = sessions[Key(profileID: id, kind: .proxy)], session.process.isRunning else { return }
        try? session.control.fileHandleForWriting.write(contentsOf: Data(((interface ?? "-") + "\n").utf8))
    }

    func stop(_ profile: ServerProfile, kind: Kind = .proxy) async throws {
        let key = Key(profileID: profile.id, kind: kind)
        guard let session = sessions[key] else { return }
        try? session.control.fileHandleForWriting.close()
        for _ in 0..<45 where session.process.isRunning { try await Task.sleep(nanoseconds: 80_000_000) }
        if session.process.isRunning { session.process.terminate() }
        for _ in 0..<15 where session.process.isRunning { try await Task.sleep(nanoseconds: 80_000_000) }
        guard !session.process.isRunning else { throw UserFacingError("Соединение ещё закрывается.") }
        if sessions[key]?.process === session.process { sessions.removeValue(forKey: key) }
    }
}
