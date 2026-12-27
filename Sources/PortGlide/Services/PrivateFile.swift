import Darwin
import Foundation

/// Files containing local connection state. Only the current account may read them.
enum PrivateFile {
    static let maximumSize = 4 * 1024 * 1024

    static func read(_ url: URL) throws -> Data {
        let directory = try openDirectory(url.deletingLastPathComponent(), create: false)
        defer { close(directory) }
        let fd = openat(directory, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw fileError() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_size >= 0, info.st_size <= maximumSize,
              fchmod(fd, 0o600) == 0 else { throw CocoaError(.fileReadNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try handle.read(upToCount: maximumSize + 1) ?? Data()
        guard data.count <= maximumSize else { throw CocoaError(.fileReadTooLarge) }
        return data
    }

    static func write(_ data: Data, to url: URL) throws {
        guard data.count <= maximumSize else { throw CocoaError(.fileWriteOutOfSpace) }
        let directory = try openDirectory(url.deletingLastPathComponent(), create: true)
        defer { close(directory) }
        let name = url.lastPathComponent
        var info = stat()
        if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
                throw CocoaError(.fileWriteNoPermission)
            }
        } else if errno != ENOENT { throw fileError() }
        let temporary = ".portglide-\(UUID().uuidString)"
        let fd = openat(directory, temporary, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw fileError() }
        defer { close(fd); _ = unlinkat(directory, temporary, 0) }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
        guard fsync(fd) == 0, renameat(directory, temporary, directory, name) == 0 else { throw fileError() }
    }

    private static func openDirectory(_ url: URL, create: Bool) throws -> Int32 {
        if create {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        var info = stat()
        guard fd >= 0 else { throw fileError() }
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), fchmod(fd, 0o700) == 0 else {
            close(fd)
            throw CocoaError(.fileWriteNoPermission)
        }
        return fd
    }

    private static func fileError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
