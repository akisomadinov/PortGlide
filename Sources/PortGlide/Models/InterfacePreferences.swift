import SwiftUI

enum InterfacePreferences {
    static let showSSH = "interface.showSSH"
    static let showSOCKS5 = "interface.showSOCKS5"
    static let showWhatsApp = "interface.showWhatsApp"
    static let showSystemProxy = "interface.showSystemProxy"
    static let showApplications = "interface.showApplications"
    static let showLocalVPN = "interface.showLocalVPN"
    static let showRemoteOpenVPN = "interface.showRemoteOpenVPN"
    static let showRDP = "interface.showRDP"
    static let colorScheme = "interface.colorScheme"
    static let sectionOrder = "interface.sectionOrder"
    static let serviceOrder = "interface.serviceOrder"
    static let workOrder = "interface.workOrder"
    static let applicationOrder = "interface.applicationOrder"
    static let hiddenApplications = "interface.hiddenApplications"
    static let sections = ["connections", "work", "applications", "local"]
    static let services = ["ssh", "socks", "system", "whatsapp"]
    static let work = ["vpn", "desktop"]

    static func ordered(_ ids: [String], stored: String) -> [String] {
        var seen = Set<String>()
        return (stored.split(separator: ",").map(String.init) + ids)
            .filter { ids.contains($0) && seen.insert($0).inserted }
    }

    static func names(in stored: String) -> Set<String> {
        Set(stored.split(separator: ",").map(String.init))
    }

    static func scheme(_ value: String) -> ColorScheme? {
        switch value {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }
}

private struct NarrowLayoutKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var narrowPortGlideLayout: Bool {
        get { self[NarrowLayoutKey.self] }
        set { self[NarrowLayoutKey.self] = newValue }
    }
}
