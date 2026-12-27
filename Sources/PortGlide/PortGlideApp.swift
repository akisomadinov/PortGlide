import AppKit
import SwiftUI

@main
struct PortGlideApp: App {
    @NSApplicationDelegateAdaptor(PortGlideAppDelegate.self) private var appDelegate
    @StateObject private var profileStore = ProfileStore()
    @StateObject private var tunnelController = TunnelController()

    @AppStorage(InterfacePreferences.colorScheme) private var scheme = "system"
    @State private var trustCurrentUser = PeerAccessPolicy.trustsCurrentUser

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(profileStore)
                .environmentObject(tunnelController)
                .preferredColorScheme(InterfacePreferences.scheme(scheme))
                .onAppear { appDelegate.controller = tunnelController }
                .task {
                    configureProxyAccessIfNeeded()
                    await tunnelController.restoreSystemProxyGuard(in: profileStore.profiles)
                    await tunnelController.restoreWhatsApp(in: profileStore.profiles)
                }
        }
        .defaultSize(width: 640, height: 600)
        .windowStyle(.titleBar)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appSettings) {
                Toggle("Доверять текущему пользователю", isOn: Binding(get: { trustCurrentUser }, set: setProxyTrust))
                Button("Сбросить сохранённые разрешения прокси") {
                    do { try PeerApprovals.reset() }
                    catch {
                        let alert = NSAlert(error: error)
                        alert.runModal()
                    }
                }
            }
            CommandGroup(after: .windowSize) {
                Button("Уменьшить окно") { resizeWindow(by: -1) }.keyboardShortcut("-", modifiers: .command)
                Button("Увеличить окно") { resizeWindow(by: 1) }.keyboardShortcut("=", modifiers: .command)
            }
        }
    }

    @MainActor
    private func configureProxyAccessIfNeeded() {
        guard !PeerAccessPolicy.configured else { return }
        let alert = NSAlert()
        alert.messageText = "Доступ к PortGlide"
        alert.informativeText = "Разрешить приложениям текущего пользователя macOS пользоваться локальными прокси и RDP-туннелем, когда он включён? Выбор сохраняется. Его можно изменить в меню PortGlide."
        alert.addButton(withTitle: "Разрешить")
        alert.addButton(withTitle: "Спрашивать для приложений")
        setProxyTrust(alert.runModal() == .alertFirstButtonReturn)
    }

    @MainActor
    private func setProxyTrust(_ enabled: Bool) {
        do {
            try PeerAccessPolicy.setTrustCurrentUser(enabled)
            trustCurrentUser = enabled
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }

    private func resizeWindow(by step: CGFloat) {
        guard let window = NSApp.keyWindow, window.attachedSheet == nil, !window.styleMask.contains(.fullScreen),
              let screen = window.screen else { return }
        let bounds = screen.visibleFrame
        let previous = window.frame
        let width = min(bounds.width, max(260, previous.width + 80 * step))
        let height = min(bounds.height, max(220, previous.height + 60 * step))
        let x = min(max(previous.minX, bounds.minX), bounds.maxX - width)
        let y = min(max(previous.maxY - height, bounds.minY), bounds.maxY - height)
        window.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }
}

final class PortGlideAppDelegate: NSObject, NSApplicationDelegate {
    weak var controller: TunnelController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard SystemProxyManager.hasPersistedSession else {
            guard let controller, let profile = controller.activeDeviceProfile else { return .terminateNow }
            Task {
                await controller.stopDeviceVPN(profile)
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Сначала выключите системный proxy"
        alert.informativeText = "HTTP/HTTPS proxy macOS всё ещё направлен в PortGlide. Вернитесь в профиль и нажмите «Выключить», чтобы восстановить прежние настройки сети."
        alert.addButton(withTitle: "Вернуться")
        alert.addButton(withTitle: "Восстановить сеть и выйти")
        if alert.runModal() == .alertSecondButtonReturn, let controller {
            Task {
                let restored = await controller.restorePersistedNetwork()
                if restored, let profile = controller.activeDeviceProfile { await controller.stopDeviceVPN(profile) }
                sender.reply(toApplicationShouldTerminate: restored)
            }
            return .terminateLater
        }
        return .terminateCancel
    }
}
