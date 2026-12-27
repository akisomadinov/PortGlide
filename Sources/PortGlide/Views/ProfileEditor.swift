import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ProfileEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ServerProfile
    @State private var workHostsText: String
    @State private var errorMessage: String?
    let onSave: (ServerProfile) throws -> Void

    init(profile: ServerProfile, onSave: @escaping (ServerProfile) throws -> Void) {
        _draft = State(initialValue: profile)
        _workHostsText = State(initialValue: (profile.serverWorkHosts ?? []).joined(separator: ", "))
        self.onSave = onSave
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Страна") {
                    TextField("Название", text: $draft.name)
                    TextField("Флаг", text: $draft.flag)
                    TextField("SSH alias", text: $draft.sshAlias)
                        .disabled(draft.usesPrivateServerVPN)
                }
                Section("SOCKS5 proxy") {
                    TextField("Локальный порт", value: $draft.proxyPort, format: .number)
                    TextField(
                        "SSH alias для прокси",
                        text: Binding(get: { draft.proxySSHAlias ?? "" }, set: { draft.proxySSHAlias = $0 }),
                        prompt: Text(draft.sshAlias)
                    )
                    Text("Отдельный SSH-профиль для личного прокси. Если поле пустое, используется основной SSH alias.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if draft.deviceVPN == nil && !(draft.proxySSHAlias ?? "").isEmpty {
                        TextField("Рабочие хосты через запятую", text: $workHostsText)
                        Text("Рабочий ПК, частные IP и указанные имена используют основной SSH alias.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Системный HTTP/HTTPS proxy") {
                    TextField("Локальный порт bridge", value: $draft.systemProxyPort, format: .number)
                    Text("HTTP bridge нужен приложениям, которые не поддерживают SOCKS5 напрямую.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("Рабочий ПК") {
                    TextField("Локальный порт", value: $draft.rdpLocalPort, format: .number)
                    TextField("RDP target host", text: $draft.rdpTargetHost)
                    TextField("RDP target port", value: $draft.rdpTargetPort, format: .number)
                    if draft.deviceVPN == nil && !draft.usesPrivateServerVPN {
                        TextField("Remote OpenVPN service", text: $draft.remoteVPNService)
                    }
                }
                if draft.usesPrivateServerVPN {
                    Section("Сертификат для VPN на VPS") {
                        TextField("Файл .ovpn на этом Mac", text: Binding(get: { draft.remoteVPNIdentityPath ?? "" }, set: { draft.remoteVPNIdentityPath = $0 }))
                    }
                } else if draft.deviceVPN == nil {
                    Section("Локальный VPN-клиент") {
                        HStack {
                            TextField("Путь к .ovpn", text: $draft.vpnConfigPath)
                            Button("Выбрать…", action: chooseVPNFile)
                        }
                        Text("Сохраняется только путь; содержимое и ключи приложение не читает.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red)
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Сохранить") { save() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 560, height: 610)
    }

    private func chooseVPNFile() {
        let panel = NSOpenPanel()
        if let openVPNType = UTType(filenameExtension: "ovpn") {
            panel.allowedContentTypes = [openVPNType]
        }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Выберите OpenVPN profile (.ovpn)"
        if panel.runModal() == .OK, let url = panel.url {
            draft.vpnConfigPath = url.path
        }
    }

    private func save() {
        do {
            let hosts = workHostsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            draft.serverWorkHosts = hosts.isEmpty ? nil : hosts
            try onSave(draft)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
