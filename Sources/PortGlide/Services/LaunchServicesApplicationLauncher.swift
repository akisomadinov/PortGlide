import AppKit
import Foundation

@MainActor
final class LaunchServicesApplicationLauncher {
    private static let proxyEnvironmentKeys = [
        "ALL_PROXY",
        "HTTPS_PROXY",
        "HTTP_PROXY",
        "all_proxy",
        "https_proxy",
        "http_proxy",
        "NO_PROXY",
        "no_proxy"
    ]

    private let runner: CommandRunner

    init(runner: CommandRunner = CommandRunner()) {
        self.runner = runner
    }

    func launch(
        _ application: ManagedApplication,
        through profile: ServerProfile,
        proxyURL: String
    ) async throws {
        guard let bundlePath = application.resolvedApplicationBundlePath else {
            throw UserFacingError("Не удалось определить app bundle для \(application.name).")
        }

        let proxyEnvironment = application.proxyEnvironment(
            for: profile,
            base: [:],
            proxyURLOverride: proxyURL
        )
        let previousEnvironment = await readEnvironment()
        do {
            try await setEnvironment(proxyEnvironment)
            _ = try await runner.run(
                "/usr/bin/open",
                arguments: ["-n", "-a", bundlePath, "--args"] + application.launchArguments(
                    for: profile,
                    proxyURLOverride: proxyURL
                )
            )
            guard await waitUntilProxyEnvironment(application, environment: proxyEnvironment) else {
                throw UserFacingError(
                    "macOS запустила \(application.name) без proxy. Закройте приложение и повторите запуск из PortGlide."
                )
            }
        } catch {
            await restoreEnvironment(previousEnvironment)
            throw error
        }
        await restoreEnvironment(previousEnvironment)
    }

    private func readEnvironment() async -> [String: String] {
        var environment: [String: String] = [:]
        for key in Self.proxyEnvironmentKeys {
            guard let result = try? await runner.run(
                "/bin/launchctl",
                arguments: ["getenv", key],
                requireSuccess: false
            ) else {
                continue
            }
            let value = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                environment[key] = value
            }
        }
        return environment
    }

    private func setEnvironment(_ environment: [String: String]) async throws {
        for key in Self.proxyEnvironmentKeys {
            guard let value = environment[key] else { continue }
            _ = try await runner.run("/bin/launchctl", arguments: ["setenv", key, value])
        }
    }

    private func restoreEnvironment(_ environment: [String: String]) async {
        for key in Self.proxyEnvironmentKeys {
            if let value = environment[key] {
                _ = try? await runner.run("/bin/launchctl", arguments: ["setenv", key, value])
            } else {
                _ = try? await runner.run("/bin/launchctl", arguments: ["unsetenv", key])
            }
        }
    }

    private func waitUntilProxyEnvironment(
        _ application: ManagedApplication,
        environment: [String: String]
    ) async -> Bool {
        guard let expectedProxy = environment["ALL_PROXY"] else { return false }
        var matchingPID: pid_t?
        var stableChecks = 0

        for _ in 0..<100 {
            let applications = application.allBundleIdentifiers.flatMap {
                NSRunningApplication.runningApplications(withBundleIdentifier: $0)
            }
            let currentPID = await firstProcess(
                in: applications,
                containing: "ALL_PROXY=\(expectedProxy)"
            )
            if let currentPID, currentPID == matchingPID {
                stableChecks += 1
            } else {
                matchingPID = currentPID
                stableChecks = currentPID == nil ? 0 : 1
            }
            if stableChecks >= 15 {
                return true
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return false
    }

    private func firstProcess(
        in applications: [NSRunningApplication],
        containing expectedEnvironment: String
    ) async -> pid_t? {
        for application in applications where !application.isTerminated {
            guard let result = try? await runner.run(
                "/bin/ps",
                arguments: ["eww", "-p", String(application.processIdentifier), "-o", "command="],
                requireSuccess: false
            ) else {
                continue
            }
            if result.output.contains(expectedEnvironment) {
                return application.processIdentifier
            }
        }
        return nil
    }
}
