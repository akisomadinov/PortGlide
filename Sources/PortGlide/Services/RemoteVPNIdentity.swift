import Darwin
import Foundation

struct RemoteVPNIdentity: Encodable {
    let username: String
    let password: String
    let privateKey: String
    let tlsAuth: String

    init(profile: ServerProfile, credentials: VPNCredentials) throws {
        guard let path = profile.remoteVPNIdentityPath else {
            throw UserFacingError("Не указан файл сертификата VPN.")
        }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw UserFacingError("Не удалось открыть локальный файл сертификата VPN.") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_uid == getuid(),
              metadata.st_mode & S_IFMT == S_IFREG, metadata.st_mode & 0o077 == 0,
              metadata.st_size > 0, metadata.st_size <= 1024 * 1024,
              let data = try file.read(upToCount: 1024 * 1024 + 1), data.count <= 1024 * 1024, let text = String(data: data, encoding: .utf8) else {
            throw UserFacingError("Файл сертификата должен принадлежать вам и быть доступен только владельцу.")
        }
        func section(_ tag: String) throws -> String {
            let parts = text.components(separatedBy: "<\(tag)>")
            guard parts.count == 2, let end = parts[1].range(of: "</\(tag)>") else {
                throw UserFacingError("В локальном VPN-файле отсутствует клиентский ключ или ключ TLS.")
            }
            return parts[1][..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        username = credentials.username
        password = credentials.password
        privateKey = try section("key")
        tlsAuth = try section("tls-auth")
    }
}
