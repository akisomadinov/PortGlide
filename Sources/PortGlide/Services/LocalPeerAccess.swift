import Darwin
import Foundation
import Network

/// Loopback is machine-wide. Identify the peer from the actual established socket,
/// then ask the current user before granting an unfamiliar process access.
@MainActor
final class LocalPeerAccess {
    static let shared = LocalPeerAccess()
    private let runner = CommandRunner()
    private var decisions: [Identity: Bool] = [:]
    private var pending: [Identity: Task<Bool, Never>] = [:]

    private struct Identity: Hashable {
        let pid: Int32
        let seconds: UInt64
        let microseconds: UInt64
        let path: String
    }

    nonisolated static func socketOwner(in output: String, source: Int, destination: Int, uid: uid_t) -> Int32? {
        let endpoint = "n127.0.0.1:\(source)->127.0.0.1:\(destination)"
        var pid: Int32?, owner: uid_t?
        var result = Set<Int32>()
        for line in output.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("p") { pid = Int32(line.dropFirst()); owner = nil }
            else if line.hasPrefix("u") { owner = uid_t(line.dropFirst()) }
            else if line == endpoint, owner == uid, let pid, pid > 1 { result.insert(pid) }
        }
        return result.count == 1 ? result.first : nil
    }

    func socketOwner(source: Int, destination: Int) async -> Int32? {
        guard let result = try? await runner.run("/usr/sbin/lsof", arguments: ["-nP", "-a", "-u", String(getuid()),
            "-iTCP@127.0.0.1:\(source)", "-sTCP:ESTABLISHED", "-Fpun"], timeout: 4) else { return nil }
        return Self.socketOwner(in: result.output, source: source, destination: destination, uid: getuid())
    }

    private func identity(_ pid: Int32?) -> Identity? {
        guard let pid, pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == getuid() else { return nil }
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        return Identity(pid: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec,
                        path: String(cString: path))
    }

    func authorize(_ endpoint: NWEndpoint, listenerPort: Int) async -> Bool {
        guard case let .hostPort(host, port) = endpoint, host == .ipv4(IPv4Address.loopback),
              let peer = identity(await socketOwner(source: Int(port.rawValue), destination: listenerPort)) else { return false }
        if peer.pid != getpid() {
            if decisions[peer] == nil {
                if let request = pending[peer] { decisions[peer] = await request.value }
                else {
                    guard pending.isEmpty else { return false }
                    if decisions.count >= 128 { decisions.removeAll() }
                    let request = Task { await self.requestConsent(path: peer.path) }
                    pending[peer] = request
                    decisions[peer] = await request.value
                    pending.removeValue(forKey: peer)
                }
            }
            guard decisions[peer] == true else { return false }
        }
        return identity(await socketOwner(source: Int(port.rawValue), destination: listenerPort)) == peer
    }

    private func requestConsent(path: String) async -> Bool {
        let script = """
        on run argv
            display dialog ("Разрешить приложению подключаться через PortGlide?" & return & item 1 of argv) with title "Доступ к прокси PortGlide" buttons {"Запретить", "Разрешить"} default button "Запретить" cancel button "Запретить" giving up after 40
            return button returned of result
        end run
        """
        guard let result = try? await runner.run("/usr/bin/osascript", arguments: ["-e", script, path], timeout: 45) else { return false }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines) == "Разрешить"
    }

}
