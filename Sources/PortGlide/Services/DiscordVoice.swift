import AppKit
import Foundation
import CryptoKit

@MainActor
final class DiscordVoice {
    private var child: Process?
    private var lifetime: Pipe?
    private var watcher: Task<Void, Never>?
    private(set) var owner: ServerProfile.ID?
    private(set) var status = ConnectionState.idle
    var onChange: (() -> Void)?

    func start(for profile: ServerProfile, instance: NSRunningApplication) {
        stop()
        owner = profile.id
        let scripts: [String]
        do {
            try DiscordHelperIntegrity.verifyRunningBundle()
            scripts = try DiscordHelperIntegrity.load(from: Bundle.main.resourceURL)
        }
        catch {
            update(.warning("Проверка целостности модуля Discord не пройдена"))
            return
        }
        let process = Process()
        let pipe = Pipe()
        let events = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = ["-I", "-B", "-S", "-c", scripts[0], profile.personalProxySSHAlias, scripts[1], scripts[2]]
        process.standardInput = pipe
        process.standardOutput = events
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            update(.warning("Не удалось запустить голосовой прокси"))
            return
        }
        child = process
        lifetime = pipe
        update(.working("Разрешите подключение голоса в macOS"))
        // The main window can be closed while the client is still running.
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                if instance.isTerminated {
                    self?.stop()
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        Task { [weak self] in
            var failure = "Голосовой маршрут недоступен · возможен прямой трафик"
            do {
                for try await line in events.fileHandleForReading.bytes.lines {
                    guard let self, self.child === process else { return }
                    switch line {
                    case "SSH":
                        failure = "Нет связи с голосовым прокси на VPS"
                        self.update(.working("Подключаем голосовой прокси…"))
                    case "TUN": failure = "macOS не открыла сетевой интерфейс"
                    case "WATCH": failure = "Не удалось определить голосовой маршрут"
                    case "READY":
                        failure = "Голосовой прокси прерван · возможен прямой трафик"
                        self.update(.active("Чат через прокси · Голос готов"))
                    case "ROUTE": self.update(.working("Подключаем голосовой канал…"))
                    case "ACTIVE": self.update(.active("Чат через прокси · Медиа активно"))
                    case "CONFLICT":
                        failure = "Маршрут занят · возможен прямой трафик"
                        self.update(.warning(failure))
                    default: continue
                    }
                }
            } catch {
                // Both EOF and a broken pipe mean the voice path is unavailable.
            }
            guard let self, self.child === process else { return }
            self.stop()
            self.owner = profile.id
            self.update(.warning(failure))
        }
    }

    func isRunning(for profile: ServerProfile) -> Bool {
        owner == profile.id && child?.isRunning == true
    }

    func connectionLost() {
        guard let owner else { return }
        stop()
        self.owner = owner
        update(.warning("Прокси отключён · голос может идти напрямую"))
    }

    func stop() {
        watcher?.cancel()
        watcher = nil
        child = nil
        try? lifetime?.fileHandleForWriting.close()
        lifetime = nil
        owner = nil
        status = .idle
    }

    private func update(_ state: ConnectionState) {
        status = state
        onChange?()
    }
}
