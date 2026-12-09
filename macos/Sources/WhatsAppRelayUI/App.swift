import AppKit
import SwiftUI

@main
struct WhatsAppRelayUIApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: appDelegate.model, openWindow: { appDelegate.showWindow() },
                        addAccount: { appDelegate.showAddAccount() })
        } label: {
            MenuBarLabel(model: appDelegate.model)
        }
        .menuBarExtraStyle(.window)
    }
}

struct MenuBarLabel: View {
    @ObservedObject var model: RelayModel

    var body: some View {
        Image(nsImage: MenuBarIcon.image(health: model.health))
            .accessibilityLabel("WhatsApp Relay UI: \(model.headline)")
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static private(set) weak var shared: AppDelegate?
    let model = RelayModel()
    private var window: NSWindow?
    private var addWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        NSApp.setActivationPolicy(.accessory)
        model.onNeedsAttention = { [weak self] in self?.showWindow() }
        model.start()
        if DemoData.scene == nil { AppTunnel.shared.start() }
        if CommandLine.arguments.contains("--show-window") {
            showWindow()
        }
        if CommandLine.arguments.contains("--show-about") {
            AboutWindow.show()
        }
        if CommandLine.arguments.contains("--show-setup") {
            // `--setup-step 2`: open the wizard at that step (0 based), for screenshots.
            let step = CommandLine.arguments.firstIndex(of: "--setup-step")
                .flatMap { $0 + 1 < CommandLine.arguments.count ? Int(CommandLine.arguments[$0 + 1]) : nil }
                .flatMap(SetupWizard.Step.init(rawValue:)) ?? .whatsapp
            SetupWindow.show(at: step)
        }
        if CommandLine.arguments.contains("--show-add-account") {
            showAddAccount()
        }
        if CommandLine.arguments.contains("--show-menu-window") {
            showMenuWindow()
        }
        // `--snapshot file.png`: the frontmost window drawn to a file, for the README's screenshots
        // (no Screen Recording permission needed), then quit.
        if let index = CommandLine.arguments.firstIndex(of: "--snapshot"), index + 1 < CommandLine.arguments.count {
            let path = CommandLine.arguments[index + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                if let view = NSApp.orderedWindows.first(where: { $0.isVisible && $0.styleMask.contains(.titled) })?.contentView,
                   let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
                NSApp.terminate(nil)
            }
        }
        if DemoData.scene != nil { return }
        Updates.shared.startSchedule()

        // First run: register as a login item so the login popup works.
        // Keyed by path: a renamed or moved app is a new login item.
        let key = "didOfferLaunchAtLogin:\(Bundle.main.bundlePath)"
        if !UserDefaults.standard.bool(forKey: key) {
            UserDefaults.standard.set(true, forKey: key)
            model.launchAtLogin = true
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppTunnel.shared.stop()
    }

    /// Opening the app again (Finder, Spotlight, `open`) shows the window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    /// The menu bar dropdown in a plain window, for screenshots.
    private var menuWindow: NSWindow?
    func showMenuWindow() {
        let hosting = NSHostingController(rootView: MenuContent(model: model, openWindow: {}))
        let newWindow = NSWindow(contentViewController: hosting)
        newWindow.title = "WhatsApp Relay UI menu"
        newWindow.isReleasedWhenClosed = false
        newWindow.center()
        menuWindow = newWindow
        NSApp.activate(ignoringOtherApps: true)
        newWindow.makeKeyAndOrderFront(nil)
    }

    /// AppKit-managed so it can open without the menu being clicked (login popup).
    /// The menu bar dropdown is a floating panel: close it before opening a window,
    /// or the window opens underneath it.
    private func closeMenuPanel() {
        for panel in NSApp.windows where panel.className.contains("MenuBarExtra") && panel.isVisible {
            panel.close()
        }
    }

    /// The add account wizard, in its own small window above everything else of ours.
    func showAddAccount() {
        closeMenuPanel()
        if addWindow == nil {
            let view = AddAccountView(model: model, close: { [weak self] in self?.addWindow?.close() })
            let hosting = NSHostingController(rootView: view)
            hosting.sizingOptions = [.preferredContentSize]
            let newWindow = NSWindow(contentViewController: hosting)
            newWindow.title = "Add WhatsApp account"
            newWindow.titlebarAppearsTransparent = true
            newWindow.titleVisibility = .hidden
            newWindow.styleMask = [.titled, .closable, .fullSizeContentView]
            newWindow.isMovableByWindowBackground = true
            newWindow.isReleasedWhenClosed = false
            newWindow.delegate = self
            newWindow.center()
            addWindow = newWindow
        }
        NSApp.activate(ignoringOtherApps: true)
        addWindow?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === addWindow else { return }
        // Closed half way: take back the account that never linked.
        if model.wizardStep == .scan {
            Task { await model.wizardCancel() }
        } else {
            model.resetWizard()
        }
    }

    func showWindow() {
        closeMenuPanel()
        if window == nil {
            let hosting = NSHostingController(rootView: MainWindowView(model: model, addAccount: { [weak self] in self?.showAddAccount() }))
            // The window takes the height of its content (up to the screen), and grows
            // or shrinks as cards come and go, so there is no empty space below.
            hosting.sizingOptions = [.preferredContentSize]
            let newWindow = NSWindow(contentViewController: hosting)
            newWindow.title = "WhatsApp Relay UI"
            newWindow.styleMask = [.titled, .closable, .miniaturizable]
            newWindow.isReleasedWhenClosed = false
            newWindow.center()
            window = newWindow
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
