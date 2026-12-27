import AppKit
import Foundation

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
        guard let helper = Bundle.main.url(forResource: "discord_voice", withExtension: "py") else {
            update(.warning("Нет модуля голосовой связи"))
            return
        }
        let process = Process()
        let pipe = Pipe()
        let events = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = ["-I", "-B", "-S", helper.path, profile.personalProxySSHAlias]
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
            var failure = "Нужно разрешение macOS для голоса"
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
                        failure = "Соединение с голосовым прокси прервано"
                        self.update(.active("Прокси включён · Голос готов"))
                    case "ROUTE": self.update(.working("Подключаем голосовой канал…"))
                    case "ACTIVE": self.update(.active("Чат и голос через прокси"))
                    case "CONFLICT":
                        failure = "Маршрут голосового сервера занят"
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
