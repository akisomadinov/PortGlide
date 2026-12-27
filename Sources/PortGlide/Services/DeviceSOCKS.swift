import Foundation

@MainActor
final class DeviceSOCKS {
    private var process: Process?
    private var control: Pipe?
    private var owner: UUID?

    func owns(_ pid: Int32, profile: ServerProfile) -> Bool {
        owner == profile.id && process?.isRunning == true && process?.processIdentifier == pid
    }

    func launch(_ profile: ServerProfile, interface: String?) throws -> Process {
        guard let settings = profile.deviceVPN,
              let helper = Bundle.main.url(forResource: "portglide-proxy", withExtension: nil) else {
            throw UserFacingError("Не найден модуль SOCKS5.")
        }
        guard process?.isRunning != true else { throw UserFacingError("Прокси уже запускается.") }
        let child = Process()
        let pipe = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        let workHosts = settings.workHosts ?? []
        let destinations = Set(workHosts + [profile.rdpTargetHost]).sorted()
        let aliases = (settings.workAliases ?? [:]).map { "\($0.key)=\($0.value)" }.sorted()
        var arguments = ["-B", helper.path, profile.personalProxySSHAlias, String(profile.proxyPort), settings.profileID]
        arguments.append(contentsOf: destinations)
        arguments.append(contentsOf: aliases)
        child.arguments = arguments
        child.standardInput = pipe
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        process = child
        control = pipe
        owner = profile.id
        useInterface(interface, for: profile.id)
        return child
    }

    func useInterface(_ interface: String?, for id: UUID) {
        guard owner == id, process?.isRunning == true else { return }
        try? control?.fileHandleForWriting.write(contentsOf: Data(((interface ?? "-") + "\n").utf8))
    }

    func stop(_ profile: ServerProfile) async throws {
        guard owner == profile.id else { return }
        try? control?.fileHandleForWriting.close()
        if let process {
            for _ in 0..<45 {
                if !process.isRunning { break }
                try await Task.sleep(nanoseconds: 80_000_000)
            }
            guard !process.isRunning else { throw UserFacingError("Прокси ещё закрывает соединения.") }
        }
        control = nil
        process = nil
        owner = nil
    }
}
