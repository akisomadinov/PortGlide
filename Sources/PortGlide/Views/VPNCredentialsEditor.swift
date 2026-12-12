import SwiftUI

struct VPNCredentialsEditor: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var controller: TunnelController
    let profile: ServerProfile
    let startRDP: Bool
    @State private var username = ""
    @State private var password = ""
    @State private var submitting = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Доступ к VPN").font(.title2.bold())
            TextField("Доменный логин", text: $username).textContentType(.username)
            SecureField("Текущий пароль VPN", text: $password).textContentType(.password)
            Text("После успешного входа пароль сохранится в Связке ключей Mac. На время подключения VPS получает пароль и клиентский ключ в оперативную память.")
                .font(.caption).foregroundStyle(.secondary)
            if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction).disabled(submitting)
                Button(submitting ? "Подключение…" : "Сохранить и подключить") {
                    submitting = true
                    failure = nil
                    Task {
                        defer { submitting = false }
                        do {
                            try await controller.updateServerPassword(profile, username: username, password: password)
                            password = ""
                            dismiss()
                            if startRDP { await controller.startRDP(profile) }
                        } catch { failure = error.localizedDescription }
                    }
                }.keyboardShortcut(.defaultAction).disabled(submitting || username.isEmpty || password.isEmpty)
            }
        }
        .padding(20).frame(minWidth: 320, idealWidth: 400).fixedSize(horizontal: false, vertical: true)
        .interactiveDismissDisabled(submitting)
        .onAppear { username = controller.storedVPNCredentials(for: profile)?.username ?? "" }
    }
}
