import CryptoKit
import Darwin
import Foundation
import Security

/// Digests are inside the running executable, independent of mutable bundle resources.
/// Keep them in sync with the reviewed sources. The build/test checks reject stale values.
enum DiscordHelperIntegrity {
    static let resources = [
        ("discord_voice", "11e998a8e9d1ed75320973b04af0cdb2463568cc9f0e42264ab88d08ea004a31"),
        ("discord_route", "68d160ddcf15336c8cc45f1d5798180f22544ad77566deb008da4b4fcf982c7b"),
        ("discord_relay", "46c634f5bec7db33a1a978d61d4b029b990090e7b302e6220b07e9fbd702d173"),
    ]

    static func verifyRunningBundle() throws {
        let flags = SecCSFlags(rawValue: 0)
        var running: SecCode?
        var bundle: SecStaticCode?
        guard SecCodeCopySelf(flags, &running) == errSecSuccess, let running,
              SecCodeCheckValidity(running, flags, nil) == errSecSuccess,
              SecCodeCopyStaticCode(running, flags, &bundle) == errSecSuccess, let bundle,
              SecStaticCodeCheckValidity(bundle, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate), nil) == errSecSuccess else {
            throw UserFacingError("Подпись PortGlide не прошла проверку.")
        }
    }

    static func load(from directory: URL?) throws -> [String] {
        guard let directory else { throw UserFacingError("Ресурсы Discord недоступны.") }
        return try resources.map { name, expected in
            let url = directory.appendingPathComponent(name).appendingPathExtension("py")
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw UserFacingError("Ресурс Discord недоступен.") }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size > 0, info.st_size <= 64 * 1024 else { throw UserFacingError("Некорректный ресурс Discord.") }
            let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 64 * 1024 + 1) ?? Data()
            guard data.count <= 64 * 1024,
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == expected,
                  let source = String(data: data, encoding: .utf8) else {
                throw UserFacingError("Ресурсы Discord изменены.")
            }
            return source
        }
    }
}
