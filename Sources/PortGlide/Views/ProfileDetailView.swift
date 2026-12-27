import SwiftUI

struct ProfileDetailView: View {
    let profile: ServerProfile
    let onEdit: () -> Void
    @EnvironmentObject private var controller: TunnelController
    @State private var showsInterfaceSettings = false
    @State private var showsPassword = false
    @State private var resumeRDP = false

    @AppStorage(InterfacePreferences.showSSH) private var showSSH = true
    @AppStorage(InterfacePreferences.showSOCKS5) private var showSOCKS5 = true
    @AppStorage(InterfacePreferences.showWhatsApp) private var showWhatsApp = true
    @AppStorage(InterfacePreferences.showSystemProxy) private var showSystemProxy = true
    @AppStorage(InterfacePreferences.showApplications) private var showApplications = true
    @AppStorage(InterfacePreferences.showLocalVPN) private var showLocalVPN = true
    @AppStorage(InterfacePreferences.showRemoteOpenVPN) private var showRemoteOpenVPN = true
    @AppStorage(InterfacePreferences.showRDP) private var showRDP = true

    @AppStorage(InterfacePreferences.sectionOrder) private var sectionOrder = ""
    @AppStorage(InterfacePreferences.serviceOrder) private var serviceOrder = ""
    @AppStorage(InterfacePreferences.workOrder) private var workOrder = ""
    @AppStorage(InterfacePreferences.applicationOrder) private var applicationOrder = ""
    @AppStorage(InterfacePreferences.hiddenApplications) private var hiddenApplications = ""

    var body: some View {
        GeometryReader { area in
            let narrow = area.size.width < 430
            ScrollView {
                VStack(alignment: .leading, spacing: narrow ? 12 : 20) {
                    HStack(spacing: 10) {
                        Text(profile.flag.isEmpty ? "🌐" : profile.flag)
                            .font(.system(size: narrow ? 25 : 42))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(profile.name).font(narrow ? .headline : .largeTitle.bold())
                            Text(profile.sshAlias).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 2)
                        if narrow { headerActions.labelStyle(.iconOnly) }
                        else { headerActions }

                    }
                    ForEach(InterfacePreferences.ordered(InterfacePreferences.sections, stored: sectionOrder), id: \.self) { id in
                        switch id {
                        case "connections":
                            rows("Подключения", ids: connectionIDs) { item in
                                switch item {
                                case "ssh": sshRow
                                case "socks": proxyRow
                                case "whatsapp": whatsAppRow
                                default: systemProxyRow
                                }
                            }
                        case "applications":
                            if showApplications && !visibleApplications.isEmpty { applicationsSection }
                        case "work":
                            rows("Рабочий доступ", ids: workIDs) { item in
                                if item == "vpn" {
                                    if profile.deviceVPN != nil { deviceVPNRow } else { remoteOpenVPNRow }
                                } else {
                                    if profile.deviceVPN != nil { deviceDesktopRow } else { rdpRow }
                                }
                            }
                        default:
                            if profile.deviceVPN == nil && !profile.usesPrivateServerVPN && showLocalVPN { localVPNSection }
                        }
                    }
                }
                .padding(narrow ? 10 : 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .environment(\.narrowPortGlideLayout, narrow)
        }
        .task(id: profile.id) {
            await controller.refresh(profile)
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
                await controller.refresh(profile)
            }
        }
        .sheet(isPresented: $showsInterfaceSettings) {
            InterfaceSettingsView(deviceVPN: profile.deviceVPN != nil || profile.usesPrivateServerVPN)
        }
        .sheet(isPresented: $showsPassword) {
            VPNCredentialsEditor(profile: profile, startRDP: resumeRDP)
        }
    }

    private var headerActions: some View {
        HStack(spacing: 5) {
            Button("Вид", systemImage: "eye") { showsInterfaceSettings = true }
                .help("Вид и порядок")
            Button("Профиль", systemImage: "slider.horizontal.3", action: onEdit)
                .disabled(controller.isProfileInUse(profile))
        }
    }

    private var connectionIDs: [String] {
        let visible = ["ssh": showSSH, "socks": showSOCKS5, "system": showSystemProxy, "whatsapp": showWhatsApp]
        return InterfacePreferences.ordered(InterfacePreferences.services, stored: serviceOrder)
            .filter { visible[$0] == true }
    }

    private var workIDs: [String] {
        InterfacePreferences.ordered(InterfacePreferences.work, stored: workOrder)
            .filter { $0 == "vpn" ? showRemoteOpenVPN : showRDP }
    }

    private var visibleApplications: [ManagedApplication] {
        let apps = ManagedApplication.installed
        let hidden = InterfacePreferences.names(in: hiddenApplications)
        let order = InterfacePreferences.ordered(apps.map(\.id), stored: applicationOrder)
        return order.filter { !hidden.contains($0) }.compactMap { id in apps.first { $0.id == id } }
    }

    @ViewBuilder private func rows<V: View>(_ title: String, ids: [String], @ViewBuilder row: @escaping (String) -> V) -> some View {
        if let first = ids.first {
            GroupBox(title) {
                VStack(spacing: 0) {
                    ForEach(ids, id: \.self) { id in
                        if id != first { Divider() }
                        row(id)
                    }
                }
                .padding(.horizontal, 8)
            }
        }
    }

    private var sshRow: some View {
        ServiceListRow(
            title: "SSH",
            subtitle: "Проверка доступа через \(profile.sshAlias)",
            systemImage: "key.horizontal",
            state: connectionState.ssh,
            primaryTitle: "Проверить",
            primaryAction: { Task { await controller.checkSSH(profile) } }
        )
    }

    private var proxyRow: some View {
        ServiceListRow(
            title: "SOCKS5 Proxy",
            subtitle: profile.proxySSHAlias.map { "127.0.0.1:\(profile.proxyPort) · \($0)" }
                ?? "127.0.0.1:\(profile.proxyPort)",
            systemImage: "network",
            state: connectionState.proxy,
            primaryTitle: connectionState.proxy.isActive ? "Выключить" : "Включить",
            primaryAction: {
                Task {
                    if connectionState.proxy.isActive {
                        await controller.stopProxy(profile)
                    } else {
                        await controller.startProxy(profile)
                    }
                }
            },
            primaryDisabled: connectionState.whatsApp.isWorking
        )
    }

    private var whatsAppRow: some View {
        let inUse = controller.whatsAppOwner.map { $0 != profile.id } ?? false
        let enabled = connectionState.whatsApp.isActive
        return ServiceListRow(
            title: "WhatsApp",
            subtitle: "127.0.0.1 · Чат \(WhatsAppChannel.chat.rawValue) · Медиа \(WhatsAppChannel.media.rawValue)",
            systemImage: "message",
            state: inUse ? .ready("Включено в другом профиле") : connectionState.whatsApp,
            primaryTitle: enabled ? "Выключить" : "Включить",
            primaryAction: {
                if enabled { controller.stopWhatsApp(profile) }
                else { Task { await controller.startWhatsApp(profile) } }
            },
            primaryDisabled: inUse || connectionState.proxy.isWorking
        )
        .help("В WhatsApp укажите адрес 127.0.0.1 и порты из этой строки. Для чата оставьте TLS выключенным. Прокси не поддерживает звонки.")
    }

    private var systemProxyRow: some View {
        let hasSession = controller.hasSystemProxySession(for: profile)
        return ServiceListRow(
            title: "Системный HTTP/HTTPS proxy",
            subtitle: "127.0.0.1:\(profile.systemProxyPort) → SOCKS5 :\(profile.proxyPort)",
            systemImage: "network.badge.shield.half.filled",
            state: connectionState.systemProxy,
            primaryTitle: connectionState.systemProxy.isActive || hasSession ? "Выключить" : "Включить",
            primaryAction: {
                Task {
                    if connectionState.systemProxy.isActive || hasSession {
                        await controller.stopSystemProxy(profile)
                    } else {
                        await controller.startSystemProxy(profile)
                    }
                }
            }
        )
    }

    private var remoteOpenVPNRow: some View {
        ServiceListRow(
            title: "OpenVPN на VPS",
            subtitle: profile.usesPrivateServerVPN ? profile.name : (profile.remoteVPNService.isEmpty ? "Сервис не настроен" : profile.remoteVPNService),
            systemImage: "shield.lefthalf.filled",
            state: connectionState.remoteVPN,
            primaryTitle: connectionState.remoteVPN.isActive ? "Выключить" : "Включить",
            primaryAction: {
                Task {
                    if connectionState.remoteVPN.isActive {
                        await controller.stopRemoteVPN(profile)
                    } else if await controller.needsServerPassword(profile) {
                        resumeRDP = false
                        showsPassword = true
                    } else {
                        await controller.startRemoteVPN(profile)
                    }
                }
            },
            secondaryTitle: profile.usesPrivateServerVPN ? "Обновить пароль" : nil,
            secondaryAction: { resumeRDP = false; showsPassword = true }
        )
    }

    private var rdpRow: some View {
        ServiceListRow(
            title: "RDP-туннель",
            subtitle: "127.0.0.1:\(profile.rdpLocalPort) → \(profile.rdpTargetHost):\(profile.rdpTargetPort)",
            systemImage: "desktopcomputer",
            state: connectionState.rdp,
            primaryTitle: connectionState.rdp.isActive ? "Выключить" : "Включить",
            primaryAction: {
                Task {
                    if connectionState.rdp.isActive {
                        await controller.stopRDP(profile)
                    } else if await controller.needsServerPassword(profile) {
                        resumeRDP = true
                        showsPassword = true
                    } else {
                        await controller.startRDP(profile)
                    }
                }
            }
        )
    }

    private var applicationsSection: some View {
        GroupBox("Приложения через SOCKS5") {
            VStack(spacing: 0) {
                ForEach(Array(visibleApplications.enumerated()), id: \.element.id) { index, application in
                    if index > 0 { Divider() }
                    let appState = controller.state(for: application, profile: profile)
                    let canRelaunch = controller.canRelaunch(application, profile: profile)
                    let relaunchTitle = application.id == "discord" ? "Подключить с прокси" : "Перезапустить с прокси"
                    ServiceListRow(
                        title: application.displayName,
                        subtitle: application.id == "discord"
                            ? "Чат и голос · \(profile.name)"
                            : "Запуск через \(profile.name) · 127.0.0.1:\(profile.proxyPort)",
                        systemImage: application.systemImage,
                        state: appState,
                        primaryTitle: canRelaunch ? relaunchTitle : (appState.isActive ? "Уже запущено" : "Запустить"),
                        primaryAction: {
                            Task {
                                if canRelaunch { await controller.relaunch(application, through: profile) }
                                else { await controller.launch(application, through: profile) }
                            }
                        },
                        primaryDisabled: (appState.isActive && !canRelaunch)
                            || application.resolvedBinaryPath == nil
                    )
                }
            }
            .padding(.horizontal, 8)
        }
    }

    private var deviceVPNRow: some View {
        let running = controller.managesVPN(profile)
        return ServiceListRow(
            title: "VPN через " + profile.name,
            subtitle: "OpenVPN Connect на этом Mac",
            systemImage: "lock.shield",
            state: connectionState.localVPN,
            primaryTitle: running ? "Отключить" : "Подключить",
            primaryAction: { Task {
                if running { await controller.stopDeviceVPN(profile) }
                else { await controller.startDeviceVPN(profile) }
            } }
        )
    }

    private var deviceDesktopRow: some View {
        ServiceListRow(
            title: "RDP-туннель",
            subtitle: "127.0.0.1:\(profile.rdpLocalPort)",
            systemImage: "desktopcomputer",
            state: connectionState.rdp,
            primaryTitle: controller.managesDesktop(profile) ? "Отключить" : "Включить",
            primaryAction: { Task { await controller.toggleDeviceDesktop(profile) } },
            primaryDisabled: connectionState.localVPN.isWorking
        )
    }

    private var localVPNSection: some View {
        GroupBox("Локальный VPN-профиль") {
            ServiceListRow(
                title: profile.vpnConfigPath.isEmpty
                    ? "Файл .ovpn не выбран"
                    : URL(fileURLWithPath: profile.vpnConfigPath).lastPathComponent,
                subtitle: "Не связан с RDP и открывается только вручную",
                systemImage: "doc.badge.gearshape",
                state: connectionState.localVPN,
                primaryTitle: "Открыть",
                primaryAction: { Task { await controller.openLocalVPN(profile) } }
            )
            .padding(.horizontal, 8)
        }
    }

    private var connectionState: ProfileConnectionState {
        controller.state(for: profile)
    }
}
