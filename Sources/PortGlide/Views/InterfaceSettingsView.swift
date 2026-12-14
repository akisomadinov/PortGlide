import SwiftUI

struct InterfaceSettingsView: View {
    let deviceVPN: Bool
    @Environment(\.dismiss) private var dismiss
    @AppStorage(InterfacePreferences.colorScheme) private var scheme = "system"
    @AppStorage(InterfacePreferences.showSSH) private var showSSH = true
    @AppStorage(InterfacePreferences.showSOCKS5) private var showSOCKS5 = true
    @AppStorage(InterfacePreferences.showWhatsApp) private var showWhatsApp = true
    @AppStorage(InterfacePreferences.showSystemProxy) private var showSystemProxy = true
    @AppStorage(InterfacePreferences.showApplications) private var showApplications = true
    @AppStorage(InterfacePreferences.showLocalVPN) private var showLocalVPN = true
    @AppStorage(InterfacePreferences.showRemoteOpenVPN) private var showVPN = true
    @AppStorage(InterfacePreferences.showRDP) private var showRDP = true
    @AppStorage(InterfacePreferences.sectionOrder) private var sections = ""
    @AppStorage(InterfacePreferences.serviceOrder) private var services = ""
    @AppStorage(InterfacePreferences.workOrder) private var work = ""
    @AppStorage(InterfacePreferences.applicationOrder) private var apps = ""
    @AppStorage(InterfacePreferences.hiddenApplications) private var hidden = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Вид").font(.title2.bold())
                Spacer()
                Button("Готово") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding()
            Divider()
            Form {
                Picker("Оформление", selection: $scheme) {
                    Text("Системное").tag("system")
                    Text("Светлое").tag("light")
                    Text("Тёмное").tag("dark")
                }
                Section("Порядок разделов") {
                    preferenceRows("sections", ids: InterfacePreferences.sections,
                                   shown: deviceVPN ? ["connections", "work", "applications"] : InterfacePreferences.sections,
                                   order: $sections,
                                   titles: ["connections": "Подключения", "work": "Рабочий доступ",
                                            "applications": "Приложения", "local": "Локальный VPN"]) { id in
                        switch id {
                        case "applications": return $showApplications
                        case "local": return $showLocalVPN
                        default: return nil
                        }
                    }
                }
                Section("Подключения") {
                    preferenceRows("services", ids: InterfacePreferences.services, order: $services,
                                   titles: ["ssh": "SSH", "socks": "SOCKS5", "system": "Системный прокси",
                                            "whatsapp": "WhatsApp"]) { id in
                        switch id {
                        case "ssh": return $showSSH
                        case "socks": return $showSOCKS5
                        case "whatsapp": return $showWhatsApp
                        default: return $showSystemProxy
                        }
                    }
                }
                Section("Рабочий доступ") {
                    preferenceRows("work", ids: InterfacePreferences.work, order: $work,
                                   titles: ["vpn": "OpenVPN", "desktop": "RDP-туннель"]) { id in
                        id == "vpn" ? $showVPN : $showRDP
                    }
                }
                let installed = ManagedApplication.installed
                if !installed.isEmpty {
                    Section("Приложения") {
                        preferenceRows("apps", ids: ManagedApplication.supported.map(\.id), shown: installed.map(\.id),
                                       order: $apps, titles: Dictionary(uniqueKeysWithValues: installed.map { ($0.id, $0.displayName) })) { id in
                            Binding(get: { !InterfacePreferences.names(in: hidden).contains(id) }, set: { visible in
                                var ids = InterfacePreferences.names(in: hidden)
                                if visible { ids.remove(id) } else { ids.insert(id) }
                                hidden = ids.sorted().joined(separator: ",")
                            })
                        }
                    }
                }
                Button("Показать всё") {
                    showSSH = true
                    showSOCKS5 = true
                    showSystemProxy = true
                    showWhatsApp = true
                    showApplications = true
                    showLocalVPN = true
                    showVPN = true
                    showRDP = true
                    hidden = ""
                }
            }
            .formStyle(.grouped)
        }
        .frame(minWidth: 295, idealWidth: 380, maxWidth: 500, minHeight: 230, idealHeight: 520, maxHeight: 650)
        .preferredColorScheme(InterfacePreferences.scheme(scheme))
    }

    private func preferenceRows(_ group: String, ids: [String], shown: [String]? = nil, order: Binding<String>,
                                titles: [String: String], visibility: (String) -> Binding<Bool>?) -> some View {
        let all = InterfacePreferences.ordered(ids, stored: order.wrappedValue)
        let visible = all.filter { (shown ?? ids).contains($0) }
        let rows = visible.map { ($0, visibility($0)) }
        func move(_ source: String, to target: String) {
            guard let from = visible.firstIndex(of: source), let to = visible.firstIndex(of: target), from != to else { return }
            var arranged = visible
            arranged.insert(arranged.remove(at: from), at: to)
            var replacement = arranged.makeIterator()
            order.wrappedValue = all.map { visible.contains($0) ? (replacement.next() ?? $0) : $0 }.joined(separator: ",")
        }
        return ForEach(Array(rows.enumerated()), id: \.element.0) { index, row in
            let (id, binding) = row
            let title = titles[id] ?? id
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal").foregroundStyle(.secondary)
                if let binding { Toggle(title, isOn: binding).toggleStyle(.checkbox) }
                else { Text(title) }
                Spacer()
                Button {
                    if index > 0 { move(id, to: visible[index - 1]) }
                } label: { Image(systemName: "chevron.up") }
                .disabled(index == 0)
                .accessibilityLabel("Поднять " + title)
                Button {
                    if index + 1 < visible.count { move(id, to: visible[index + 1]) }
                } label: { Image(systemName: "chevron.down") }
                .disabled(index + 1 == visible.count)
                .accessibilityLabel("Опустить " + title)
            }
            .buttonStyle(.borderless)
            .contentShape(Rectangle())
            .draggable(group + "|" + id)
            .dropDestination(for: String.self) { items, _ in
                guard let item = items.first, item.hasPrefix(group + "|") else { return false }
                let source = String(item.dropFirst(group.count + 1))
                guard visible.contains(source) else { return false }
                move(source, to: id)
                return true
            }
        }
    }
}
