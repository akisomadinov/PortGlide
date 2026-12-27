import Foundation

@MainActor
final class ProfileStore: ObservableObject {
    @Published private(set) var profiles: [ServerProfile] = []
    @Published var selectedID: ServerProfile.ID?
    @Published var persistenceError: String?

    private let fileURL: URL
    private let backupFileURL: URL
    private let removeCredentials: (UUID) throws -> Void

    init(fileURL: URL? = nil, backupFileURL: URL? = nil,
         removeCredentials: @escaping (UUID) throws -> Void = { try VPNCredentialStore().remove(profileID: $0) }) {
        self.fileURL = fileURL ?? Self.defaultFileURL
        self.backupFileURL = backupFileURL ?? Self.defaultBackupFileURL
        self.removeCredentials = removeCredentials
        load()
    }

    var selectedProfile: ServerProfile? {
        profiles.first(where: { $0.id == selectedID })
    }

    func upsert(_ profile: ServerProfile) throws {
        let valid = try profile.validated()
        if let index = profiles.firstIndex(where: { $0.id == valid.id }) {
            profiles[index] = valid
        } else {
            profiles.append(valid)
        }
        profiles.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        selectedID = valid.id
        try persist()
    }

    func remove(_ profile: ServerProfile) throws {
        try removeCredentials(profile.id)
        profiles.removeAll { $0.id == profile.id }
        if selectedID == profile.id { selectedID = profiles.first?.id }
        try persist()
    }

    func resetDefaults() throws {
        for profile in profiles { try removeCredentials(profile.id) }
        profiles = [.example]
        selectedID = ServerProfile.example.id
        try persist()
    }

    private func load() {
        do {
            profiles = try loadProfiles(from: fileURL)
            selectedID = profiles.first?.id
        } catch {
            do {
                profiles = try loadProfiles(from: backupFileURL)
                selectedID = profiles.first?.id
                try write(profiles, to: fileURL)
                persistenceError = "Основной файл профилей был восстановлен из резервной копии. Проверьте настройки."
            } catch {
                if profiles.isEmpty {
                    profiles = [.example]
                    selectedID = ServerProfile.example.id
                }
                if FileManager.default.fileExists(atPath: fileURL.path) || FileManager.default.fileExists(atPath: backupFileURL.path) {
                    persistenceError = "Не удалось восстановить профили. Исходные файлы сохранены."
                } else {
                    do { try persist() } catch { persistenceError = error.localizedDescription }
                }
            }
            return
        }
        guard profiles.allSatisfy({ (try? $0.validated()) != nil }) else {
            persistenceError = "Некоторые профили требуют проверки. Их настройки сохранены."
            return
        }
        do { try write(profiles, to: backupFileURL) }
        catch { persistenceError = "Не удалось обновить резервную копию. Основной файл сохранён." }
    }

    private func persist() throws {
        try write(profiles, to: fileURL)
        try write(profiles, to: backupFileURL)
    }

    private func loadProfiles(from url: URL) throws -> [ServerProfile] {
        let data = try PrivateFile.read(url)
        let decoded = try JSONDecoder().decode([ServerProfile].self, from: data)
        return decoded.map { (try? $0.validated()) ?? $0 }
    }

    private func write(_ profiles: [ServerProfile], to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try PrivateFile.write(encoder.encode(profiles), to: url)
    }

    private static var defaultFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("PortGlide", isDirectory: true)
            .appendingPathComponent("profiles.json")
    }

    private static var defaultBackupFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("PortGlide", isDirectory: true)
            .appendingPathComponent("profiles.backup.json")
    }
}
