import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var store: ProfileStore
    @EnvironmentObject private var controller: TunnelController
    @State private var editedProfile: ServerProfile?
    @State private var profileToDelete: ServerProfile?

    var body: some View {
        GeometryReader { space in
            if space.size.width < 630 {
                VStack(spacing: 0) {
                    if store.profiles.count > 1 {
                        Picker("Профиль", selection: $store.selectedID) {
                            ForEach(store.profiles) { profile in Text(profile.name).tag(Optional(profile.id)) }
                        }.padding(.horizontal)
                    }
                    if store.selectedProfile == nil {
                        Button("Добавить профиль") { addProfile() }
                    }
                    detail
                }
            } else {
                NavigationSplitView { sidebar } detail: { detail }
            }
        }
        .sheet(item: $editedProfile) { profile in
            ProfileEditor(profile: profile) { updated in
                guard !controller.isProfileInUse(profile) else { throw UserFacingError("Сначала отключите соединения профиля.") }
                try store.upsert(updated)
            }
        }
        .alert(
            "Удалить профиль \(profileToDelete?.name ?? "")?",
            isPresented: Binding(
                get: { profileToDelete != nil },
                set: { if !$0 { profileToDelete = nil } }
            ),
            presenting: profileToDelete
        ) { profile in
            Button("Удалить", role: .destructive) {
                do {
                    guard !controller.isProfileInUse(profile) else { throw UserFacingError("Сначала отключите соединения профиля.") }
                    try store.remove(profile)
                } catch { store.persistenceError = error.localizedDescription }
            }
            Button("Отмена", role: .cancel) {}
        } message: { _ in
            Text("Активные соединения сначала нужно выключить вручную.")
        }
        .alert("Ошибка хранения профилей", isPresented: Binding(
            get: { store.persistenceError != nil },
            set: { if !$0 { store.persistenceError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.persistenceError ?? "Неизвестная ошибка")
        }
        .alert("Системный proxy", isPresented: Binding(
            get: { controller.proxyRecoveryError != nil },
            set: { if !$0 { controller.proxyRecoveryError = nil } }
        )) {
            Button("Восстановить сеть") { Task { _ = await controller.restorePersistedNetwork() } }
            Button("Закрыть", role: .cancel) {}
        } message: { Text(controller.proxyRecoveryError ?? "Проверьте сетевые настройки.") }
        .frame(
            minWidth: 260,
            maxWidth: .infinity,
            minHeight: 180,
            maxHeight: .infinity
        )
    }

    private var sidebar: some View {
        List(store.profiles, selection: $store.selectedID) { profile in
            HStack(spacing: 10) {
                Text(profile.flag.isEmpty ? "🌐" : profile.flag).font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(profile.name)
                    Text(profile.sshAlias).font(.caption).foregroundStyle(.secondary)
                }
            }
            .tag(profile.id)
            .contextMenu {
                Button("Редактировать") { editedProfile = profile }
                    .disabled(controller.isProfileInUse(profile))
                Button("Удалить", role: .destructive) { profileToDelete = profile }
                    .disabled(controller.isProfileInUse(profile))
            }
        }
        .navigationTitle("Страны")
        .toolbar {
            ToolbarItemGroup {
                Button("Добавить страну", systemImage: "plus", action: addProfile)
                Menu {
                    Button("Восстановить пример профиля") {
                        do {
                            guard !store.profiles.contains(where: controller.isProfileInUse) else {
                                throw UserFacingError("Сначала отключите все соединения.")
                            }
                            try store.resetDefaults()
                        } catch { store.persistenceError = error.localizedDescription }
                    }
                    .disabled(SystemProxyManager.hasPersistedSession || store.profiles.contains(where: controller.isProfileInUse))
                } label: {
                    Label("Дополнительно", systemImage: "ellipsis.circle")
                }
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let profile = store.selectedProfile {
            ProfileDetailView(profile: profile) { editedProfile = profile }
        } else {
            VStack(spacing: 12) {
                Image(systemName: "globe.europe.africa")
                    .font(.system(size: 42))
                    .foregroundStyle(.secondary)
                Text("Выберите страну")
                    .font(.title2)
                Text("Или добавьте новый VPS через кнопку +")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func addProfile() {
        editedProfile = ServerProfile(name: "Новая страна", flag: "🌐", sshAlias: "new-vps",
                                      proxyPort: nextFreePort(start: 1091), systemProxyPort: nextFreePort(start: 11091),
                                      rdpLocalPort: nextFreePort(start: 13391), rdpTargetHost: "127.0.0.1")
    }

    private func nextFreePort(start: Int) -> Int {
        let used = Set(store.profiles.flatMap { [$0.proxyPort, $0.systemProxyPort, $0.rdpLocalPort] })
        return (start...65535).first(where: { !used.contains($0) }) ?? start
    }
}
