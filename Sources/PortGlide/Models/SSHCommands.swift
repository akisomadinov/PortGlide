import Foundation

enum SSHCommands {
    static func checkConfig(for profile: ServerProfile) -> [String] {
        ["-G", "--", profile.sshAlias]
    }

    static func checkAccess(for profile: ServerProfile) -> [String] {
        ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "StrictHostKeyChecking=yes", "--", profile.sshAlias, "true"]
    }

    static func proxy(for profile: ServerProfile) -> [String] {
        [
            "-N", "-D", "127.0.0.1:\(profile.proxyPort)",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=4",
            "-o", "TCPKeepAlive=yes",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-a", "-x", "--",
            profile.personalProxySSHAlias
        ]
    }

    static func rdp(for profile: ServerProfile) -> [String] {
        let forwarding = "127.0.0.1:\(profile.rdpLocalPort):\(profile.rdpTargetHost):\(profile.rdpTargetPort)"
        return [
            "-N", "-L", forwarding,
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=4",
            "-o", "TCPKeepAlive=yes",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-a", "-x", "--",
            profile.sshAlias
        ]
    }

    static func checkRemoteRDP(for profile: ServerProfile) -> [String] {
        let command = "timeout 5 nc -z -w 3 \(profile.rdpTargetHost) \(profile.rdpTargetPort)"
        return ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "StrictHostKeyChecking=yes", "--", profile.sshAlias, command]
    }

    static func remoteVPNStatus(for profile: ServerProfile) -> [String] {
        if profile.usesPrivateServerVPN { return privateVPN("status", for: profile) }
        return [
            "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "StrictHostKeyChecking=yes", "--", profile.sshAlias,
            "/bin/systemctl is-active \(profile.remoteVPNService)"
        ]
    }

    static func startRemoteVPN(for profile: ServerProfile) -> [String] {
        remoteVPNAction("start", profile: profile)
    }

    static func stopRemoteVPN(for profile: ServerProfile) -> [String] {
        if profile.usesPrivateServerVPN { return privateVPN("stop", for: profile) }
        return remoteVPNAction("stop", profile: profile)
    }

    enum CredentialAction: String { case start, update }

    static func vpnPreflight(for profile: ServerProfile) -> [String] {
        privateVPN("check", for: profile)
    }

    static func sendVPNCredentials(_ action: CredentialAction, for profile: ServerProfile) -> [String] {
        privateVPN(action.rawValue, for: profile)
    }

    private static func privateVPN(_ action: String, for profile: ServerProfile) -> [String] {
        let helper = "/usr/local/libexec/portglide-work-vpn \(action)"
        return ["-T", "-a", "-x", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                "-o", "ConnectTimeout=8", "--", profile.sshAlias, ["status", "check"].contains(action) ? helper : "sudo -n " + helper]
    }

    private static func remoteVPNAction(_ action: String, profile: ServerProfile) -> [String] {
        [
            "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "StrictHostKeyChecking=yes", "--", profile.sshAlias,
            "sudo -n /bin/systemctl \(action) \(profile.remoteVPNService)"
        ]
    }
}
