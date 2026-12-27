import CryptoKit
import Darwin
import Foundation
import Network

/// A single local account preference, shared with the bundled Python listeners.
enum PeerAccessPolicy {
    private static let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("PortGlide/proxy-access-policy")
    private static let trust = Data("trust-current-user\n".utf8)
    private static let confirm = Data("confirm-applications\n".utf8)

    static var trustsCurrentUser: Bool { mode(at: file) == true }
    static var configured: Bool { mode(at: file) != nil }

    static func mode(at url: URL) -> Bool? {
        guard let data = try? PrivateFile.read(url) else { return nil }
        if data == trust { return true }
        if data == confirm { return false }
        return nil
    }

    static func setTrustCurrentUser(_ enabled: Bool) throws {
        try PrivateFile.write(enabled ? trust : confirm, to: file)
    }
}

/// Loopback is machine-wide. Identify the peer from the actual established socket,
/// then ask the current user before granting an unfamiliar process access.
@MainActor
final class LocalPeerAccess {
    static let shared = LocalPeerAccess()
    private let runner = CommandRunner()
    private var decisions: [Identity: Bool] = [:]
    private var pending: [Decision: Task<Bool, Never>] = [:]

    private enum Decision: Hashable {
        case process(Identity)
        case signed(String)
    }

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

    nonisolated static func signedApprovalKey(path: String, signature: String, scope: String) -> String? {
        guard path.contains(".app/Contents/"), scope.range(of: "^(proxy|rdp):[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", options: .regularExpression) != nil else { return nil }
        var fields: [String: String] = [:]
        let lines = signature.split(whereSeparator: \.isNewline)
        for line in lines {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2 { fields[String(parts[0])] = String(parts[1]) }
        }
        guard lines.contains(where: { $0.hasPrefix("CodeDirectory ") && $0.contains("runtime") }),
              let team = fields["TeamIdentifier"], team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
              let identifier = fields["Identifier"], !identifier.isEmpty,
              let digest = fields["CDHash"], digest.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil else { return nil }
        let data = Data([scope, path, team, identifier, digest].joined(separator: "\0").utf8)
        return String(scope.prefix { $0 != ":" }) + "-" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func signedApproval(_ peer: Identity, scope: String?) async -> String? {
        guard let scope, peer.path.contains(".app/Contents/") else { return nil }
        let pid = String(peer.pid)
        guard (try? await runner.run("/usr/bin/codesign", arguments: ["--verify", "--strict", pid], timeout: 3)) != nil,
              let details = try? await runner.run("/usr/bin/codesign", arguments: ["--display", "--verbose=4", pid], timeout: 3),
              identity(peer.pid) == peer else { return nil }
        return Self.signedApprovalKey(path: peer.path, signature: details.output, scope: scope)
    }

    func authorize(_ endpoint: NWEndpoint, listenerPort: Int, scope: String? = nil) async -> Bool {
        guard case let .hostPort(host, port) = endpoint, host == .ipv4(IPv4Address.loopback),
              let peer = identity(await socketOwner(source: Int(port.rawValue), destination: listenerPort)) else { return false }
        if peer.pid != getpid() && !PeerAccessPolicy.trustsCurrentUser {
            let approval = await signedApproval(peer, scope: scope)
            if !PeerApprovals.contains(approval), decisions[peer] == nil {
                let key = approval.map(Decision.signed) ?? .process(peer)
                if let request = pending[key] { _ = await request.value }
                else {
                    guard pending.isEmpty else { return false }
                    if decisions.count >= 128 { decisions.removeAll() }
                    let request = Task {
                        var allowed = await self.requestConsent(path: peer.path, remember: approval != nil)
                        if allowed {
                            allowed = self.identity(await self.socketOwner(source: Int(port.rawValue), destination: listenerPort)) == peer
                        }
                        if allowed, let approval {
                            allowed = await self.signedApproval(peer, scope: scope) == approval
                        }
                        if !allowed || !PeerApprovals.remember(approval) {
                            self.decisions[peer] = allowed
                        }
                        return allowed
                    }
                    pending[key] = request
                    _ = await request.value
                    pending.removeValue(forKey: key)
                }
            }
            guard PeerApprovals.contains(approval) || decisions[peer] == true else { return false }
            if let approval, await signedApproval(peer, scope: scope) != approval { return false }
        }
        return identity(await socketOwner(source: Int(port.rawValue), destination: listenerPort)) == peer
    }

    private func requestConsent(path: String, remember: Bool) async -> Bool {
        let script = """
        on run argv
            display dialog ("Разрешить приложению подключаться через PortGlide?" & return & item 1 of argv & return & item 2 of argv) with title "Доступ к прокси PortGlide" buttons {"Запретить", "Разрешить"} default button "Запретить" cancel button "Запретить" giving up after 40
            return button returned of result
        end run
        """
        let explanation = remember ? "Разрешение сохранится для этой версии приложения." : "Разрешение действует до завершения процесса."
        guard let result = try? await runner.run("/usr/bin/osascript", arguments: ["-e", script, path, explanation], timeout: 45) else { return false }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines) == "Разрешить"
    }
}

/// Shared with the bundled proxy helpers. The macOS account is the configuration trust boundary.
enum PeerApprovals {
    private static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("PortGlide/peer-approvals", isDirectory: true)
    private static let token = Data("allow\n".utf8)

    static func contains(_ key: String?) -> Bool {
        guard let key else { return false }
        return (try? PrivateFile.read(directory.appendingPathComponent(key))) == token
    }

    static func remember(_ key: String?) -> Bool {
        guard let key else { return false }
        do {
            try PrivateFile.write(token, to: directory.appendingPathComponent(key))
            return true
        } catch { return false }
    }

    static func reset() throws {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return }
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid() else { throw CocoaError(.fileWriteNoPermission) }
        let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        for entry in entries where entry.range(of: "^(proxy|rdp)-[0-9a-f]{64}$", options: .regularExpression) != nil {
            guard unlinkat(fd, entry, 0) == 0 || errno == ENOENT else { throw CocoaError(.fileWriteNoPermission) }
        }
    }
}
