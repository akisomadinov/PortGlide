import Darwin
import Foundation

struct CommandResult {
    let status: Int32
    let output: String
}

enum CommandError: LocalizedError {
    case failedToLaunch(String)
    case timedOut
    case outputLimit
    case nonZeroExit(executable: String, status: Int32, output: String)

    var errorDescription: String? {
        switch self {
        case .timedOut: return "Истекло время выполнения команды."
        case .outputLimit: return "Слишком большой вывод команды."
        case let .failedToLaunch(message):
            return "Не удалось запустить системную команду: \(message)"
        case let .nonZeroExit(executable, status, output):
            let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty
                ? "Команда \(executable) завершилась с кодом \(status)."
                : "\(detail) (код \(status))"
        }
    }
}

final class CommandRunner: Sendable {
    func run(
        _ executable: String,
        arguments: [String],
        requireSuccess: Bool = true,
        input: Data? = nil,
        timeout: TimeInterval = 30
    ) async throws -> CommandResult {
        let cancellation = CommandCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        try self.execute(executable, arguments: arguments, requireSuccess: requireSuccess,
                                         input: input, timeout: timeout, cancellation: cancellation)
                    })
                }
            }
        } onCancel: { cancellation.cancel() }
    }

    private func execute(
        _ executable: String, arguments: [String], requireSuccess: Bool,
        input: Data?, timeout: TimeInterval, cancellation: CommandCancellation
    ) throws -> CommandResult {
        let process = Process()
        let output = Pipe()
        let inputPipe = input.map { _ in Pipe() }
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        process.standardInput = inputPipe ?? FileHandle.nullDevice
        let reader = output.fileHandleForReading
        var writer = inputPipe?.fileHandleForWriting
        let readFD = reader.fileDescriptor
        let writeFD = writer?.fileDescriptor ?? -1
        guard fcntl(readFD, F_SETFL, O_NONBLOCK) != -1,
              writeFD < 0 || (fcntl(writeFD, F_SETFL, O_NONBLOCK) != -1 && fcntl(writeFD, F_SETNOSIGPIPE, 1) != -1) else {
            throw CommandError.failedToLaunch("Не удалось настроить каналы команды.")
        }
        defer { try? reader.close(); try? writer?.close() }
        guard !cancellation.isCancelled else { throw CancellationError() }
        do { try process.run() } catch { throw CommandError.failedToLaunch(error.localizedDescription) }
        try? output.fileHandleForWriting.close()
        try? inputPipe?.fileHandleForReading.close()
        defer {
            if process.isRunning {
                process.terminate()
                for _ in 0..<20 where process.isRunning { usleep(25_000) }
                if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var data = Data(), sent = 0
        var exceeded = false
        var buffer = [UInt8](repeating: 0, count: 16_384)
        let maximumOutput = 256 * 1024
        while true {
            guard !cancellation.isCancelled else { throw CancellationError() }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw CommandError.timedOut }
            let count = Darwin.read(readFD, &buffer, buffer.count)
            if count > 0 {
                let remaining = max(0, maximumOutput - data.count)
                data.append(contentsOf: buffer.prefix(min(count, remaining)))
                if count > remaining { exceeded = true }
            } else if count < 0 && errno != EAGAIN && errno != EINTR { throw CommandError.failedToLaunch("Не удалось прочитать вывод команды.") }
            if let input, let activeWriter = writer {
                if sent < input.count {
                    let written = input.withUnsafeBytes { bytes in
                        Darwin.write(writeFD, bytes.baseAddress!.advanced(by: sent), input.count - sent)
                    }
                    if written > 0 { sent += written }
                    else if written < 0 && errno != EAGAIN && errno != EINTR {
                        try? activeWriter.close(); writer = nil
                    }
                }
                if sent == input.count { try? activeWriter.close(); writer = nil }
            }
            if !process.isRunning && count <= 0 { break }
            if count <= 0 { usleep(10_000) }
        }
        if exceeded { throw CommandError.outputLimit }
        let result = CommandResult(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
        if requireSuccess && result.status != 0 {
            throw CommandError.nonZeroExit(executable: executable, status: result.status, output: result.output)
        }
        return result
    }

    func launch(
        _ executable: String,
        arguments: [String],
        environment: [String: String]? = nil
    ) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
            return process
        } catch {
            throw CommandError.failedToLaunch(error.localizedDescription)
        }
    }
}

private final class CommandCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}
