import Foundation

enum ProxyLaunchMode: Hashable {
    case chromium
    case chromiumHTTP
    case jetBrains
}

struct ManagedApplication: Identifiable, Hashable {
    let id: String
    let name: String
    let binaryPath: String
    let fallbackBinaryPaths: [String]
    let bundleIdentifier: String
    let fallbackBundleIdentifiers: [String]
    let processNames: [String]
    let systemImage: String
    let proxyLaunchMode: ProxyLaunchMode

    init(
        id: String,
        name: String,
        binaryPath: String,
        fallbackBinaryPaths: [String] = [],
        bundleIdentifier: String,
        fallbackBundleIdentifiers: [String] = [],
        processNames: [String] = [],
        systemImage: String,
        proxyLaunchMode: ProxyLaunchMode = .chromium
    ) {
        self.id = id
        self.name = name
        self.binaryPath = binaryPath
        self.fallbackBinaryPaths = fallbackBinaryPaths
        self.bundleIdentifier = bundleIdentifier
        self.fallbackBundleIdentifiers = fallbackBundleIdentifiers
        self.processNames = processNames
        self.systemImage = systemImage
        self.proxyLaunchMode = proxyLaunchMode
    }

    var resolvedBinaryPath: String? {
        ([binaryPath] + fallbackBinaryPaths).first {
            FileManager.default.isExecutableFile(atPath: $0)
        }
    }

    var resolvedApplicationBundlePath: String? {
        guard let executable = resolvedBinaryPath else { return nil }
        var url = URL(fileURLWithPath: executable)
        while url.path != "/" {
            if url.pathExtension == "app" { return url.path }
            url.deleteLastPathComponent()
        }
        return nil
    }

    var allBundleIdentifiers: [String] {
        [bundleIdentifier] + fallbackBundleIdentifiers
    }

    var supportsProxyRelaunch: Bool { proxyLaunchMode == .chromiumHTTP || id == "opera" }

    func matchesRelaunchTarget(bundleID: String?, bundleURL: URL?) -> Bool {
        guard let bundleURL, let bundleID, allBundleIdentifiers.contains(bundleID) else { return false }
        if bundleURL.path == resolvedApplicationBundlePath { return true }

        // Discord's launcher hands off to its versioned bundle in Application Support.
        guard id == "discord", bundleURL.lastPathComponent == "Discord.app" else { return false }
        let version = bundleURL.deletingLastPathComponent()
        let root = URL.applicationSupportDirectory.appending(path: "discord")
        return version.lastPathComponent.hasPrefix("app-") && version.deletingLastPathComponent().path == root.path
    }

    var displayName: String {
        guard id == "codex", let path = resolvedApplicationBundlePath,
              let name = Bundle(path: path)?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String else { return name }
        return name
    }

    var allProcessNames: [String] {
        if !processNames.isEmpty { return processNames }
        return ([binaryPath] + fallbackBinaryPaths).compactMap {
            URL(fileURLWithPath: $0).lastPathComponent
        }
    }

    static var installed: [ManagedApplication] {
        supported.filter { $0.resolvedBinaryPath != nil }
    }

    static let supported: [ManagedApplication] = [
        ManagedApplication(
            id: "rider",
            name: "JetBrains Rider",
            binaryPath: "/Applications/Rider.app/Contents/MacOS/rider",
            bundleIdentifier: "com.jetbrains.rider",
            processNames: ["rider"],
            systemImage: "hammer",
            proxyLaunchMode: .jetBrains
        ),
        ManagedApplication(
            id: "codex",
            name: "Codex",
            binaryPath: "/Applications/Codex.app/Contents/MacOS/Codex",
            fallbackBinaryPaths: ["/Applications/ChatGPT.app/Contents/MacOS/ChatGPT"],
            bundleIdentifier: "com.openai.codex",
            fallbackBundleIdentifiers: ["com.openai.chat"],
            processNames: ["Codex", "ChatGPT"],
            systemImage: "chevron.left.forwardslash.chevron.right",
            proxyLaunchMode: .chromiumHTTP
        ),
        ManagedApplication(
            id: "opera",
            name: "Opera",
            binaryPath: "/Applications/Opera.app/Contents/MacOS/Opera",
            bundleIdentifier: "com.operasoftware.Opera",
            systemImage: "globe"
        ),
        ManagedApplication(
            id: "discord",
            name: "Discord",
            binaryPath: "/Applications/Discord.app/Contents/MacOS/Discord",
            bundleIdentifier: "com.hnc.Discord",
            systemImage: "bubble.left.and.bubble.right",
            proxyLaunchMode: .chromiumHTTP
        ),
        ManagedApplication(
            id: "claude",
            name: "Claude Desktop",
            binaryPath: "/Applications/Claude.app/Contents/MacOS/Claude",
            bundleIdentifier: "com.anthropic.claudefordesktop",
            systemImage: "sparkles"
        ),
        ManagedApplication(
            id: "code",
            name: "Visual Studio Code",
            binaryPath: "/Applications/Visual Studio Code.app/Contents/MacOS/Code",
            bundleIdentifier: "com.microsoft.VSCode",
            systemImage: "curlybraces"
        ),
        ManagedApplication(
            id: "cursor",
            name: "Cursor",
            binaryPath: "/Applications/Cursor.app/Contents/MacOS/Cursor",
            bundleIdentifier: "com.todesktop.230313mzl4w4u92",
            systemImage: "cursorarrow"
        ),
        ManagedApplication(
            id: "kiro",
            name: "Kiro",
            binaryPath: "/Applications/Kiro.app/Contents/MacOS/Kiro",
            bundleIdentifier: "dev.kiro.desktop",
            systemImage: "wand.and.stars"
        )
    ]

    func proxyEnvironment(
        for profile: ServerProfile,
        base: [String: String] = ProcessInfo.processInfo.environment,
        proxyURLOverride: String? = nil
    ) -> [String: String] {
        var environment = base
        let proxyURL = proxyURLOverride ?? "socks5h://127.0.0.1:\(profile.proxyPort)"
        let webProxy = proxyLaunchMode == .chromiumHTTP ? (proxyURLOverride ?? "http://127.0.0.1:\(profile.systemProxyPort)") : proxyURL
        environment["ALL_PROXY"] = proxyURL
        environment["HTTPS_PROXY"] = webProxy
        environment["HTTP_PROXY"] = webProxy
        environment["all_proxy"] = proxyURL
        environment["https_proxy"] = webProxy
        environment["http_proxy"] = webProxy
        if id == "codex" { environment["NODE_USE_ENV_PROXY"] = "1" }
        environment["NO_PROXY"] = "localhost,127.0.0.1,::1,*.local"
        environment["no_proxy"] = "localhost,127.0.0.1,::1,*.local"

        if proxyLaunchMode == .jetBrains {
            let options = [
                "-DsocksProxyHost=127.0.0.1",
                "-DsocksProxyPort=\(profile.proxyPort)",
                "-DsocksProxyVersion=5"
            ].joined(separator: " ")
            let existingOptions = environment["JAVA_TOOL_OPTIONS"]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            environment["JAVA_TOOL_OPTIONS"] = existingOptions.map {
                $0.isEmpty ? options : "\($0) \(options)"
            } ?? options
        }

        return environment
    }

    func launchArguments(for profile: ServerProfile, proxyURLOverride: String? = nil) -> [String] {
        switch proxyLaunchMode {
        case .chromiumHTTP:
            let endpoint = proxyURLOverride ?? "http://127.0.0.1:\(profile.systemProxyPort)"
            return ["--proxy-server=\(endpoint)", "--disable-quic"]
        case .chromium:
            let endpoint = proxyURLOverride ?? "socks5://127.0.0.1:\(profile.proxyPort)"
            return ["--proxy-server=\(endpoint)"]
        case .jetBrains:
            return []
        }
    }
}
