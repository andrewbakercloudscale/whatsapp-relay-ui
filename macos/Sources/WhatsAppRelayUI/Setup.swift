import AppKit
import SwiftUI

extension Project {
    static let raw = "https://raw.githubusercontent.com/\(repo)/main"
    static func installCommand(_ args: String) -> String { "curl -fsSL \(raw)/get.sh | bash -s -- \(args)" }
    static let serverInstallCommand = "curl -fsSL \(raw)/scripts/install-server.sh | bash"
    static let uninstallCommand = "curl -fsSL \(raw)/scripts/uninstall.sh | bash"
    static let serverGuide = URL(string: "https://github.com/\(repo)#optional-server-mode-run-it-on-a-linux-server")!
    static let chatGPTGuide = URL(string: "https://github.com/\(repo)/blob/main/docs/CHATGPT.md")!
}

/// Runs the project's own scripts (the one line installer, the uninstaller) from the app.
/// Output goes to setup.log, not a pipe: the installer replaces and relaunches this app.
@MainActor
final class SetupJob: ObservableObject {
    static let shared = SetupJob()

    enum State: Equatable { case idle, running(String), done(String), failed(String) }

    @Published private(set) var state: State = .idle
    @Published private(set) var progress = ""
    /// Where the failed run needs a terminal (sudo asked for a password).
    @Published private(set) var needsTerminal: String?

    private var timer: Timer?
    var log: URL { RelayConfig.dataDir.appendingPathComponent("setup.log") }
    var running: Bool { if case .running = state { return true }; return false }

    func run(_ title: String, _ command: String, done: String) {
        guard !running else { return }
        needsTerminal = nil
        state = .running(title)
        progress = "Starting…"
        FileManager.default.createFile(atPath: log.path, contents: Data("$ \(command)\n".utf8))
        guard let handle = try? FileHandle(forWritingTo: log) else { state = .failed("Could not write \(log.path)"); return }
        handle.seekToEndOfFile()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-lc", command]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = handle
        let log = self.log
        process.terminationHandler = { finished in
            Task { @MainActor in
                let job = SetupJob.shared
                job.timer?.invalidate()
                let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
                if finished.terminationStatus == 0 {
                    job.state = .done(done)
                } else {
                    let error = text.split(separator: "\n").last(where: { $0.hasPrefix("ERROR") }).map(String.init)
                    if text.contains("needs sudo") { job.needsTerminal = command }
                    job.state = .failed(error ?? "Stopped (exit \(finished.terminationStatus)). See setup.log.")
                }
            }
        }
        do { try process.run() } catch { state = .failed(error.localizedDescription); return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            let last = text.split(separator: "\n").last(where: { $0.hasPrefix("==>") }).map { String($0.dropFirst(4)) }
            Task { @MainActor in if let last { SetupJob.shared.progress = last } }
        }
    }

    /// Runs a command in Terminal (for sudo prompts and ssh-copy-id), without asking for
    /// Automation permission: a .command file opens in Terminal by itself.
    static func openInTerminal(_ command: String) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("whatsapp-relay-\(UUID().uuidString.prefix(8)).command")
        let script = "#!/bin/bash\nclear\necho '$ \(command.replacingOccurrences(of: "'", with: "'\\''"))'\n\(command)\necho\necho 'Done. You can close this window.'\n"
        try? script.write(to: file, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        NSWorkspace.shared.open(file)
    }
}

/// Install, move and remove, from the app: the same scripts as the README, with buttons.
/// In About; the wizard shows the same pieces as steps.
struct SetupCard: View {
    var body: some View {
        Card(title: "Setup and removal", symbol: "wrench.and.screwdriver", tint: Theme.teal) {
            HStack {
                Text("Step by step: where it runs, assistant replies, ChatGPT.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button { SetupWindow.show() } label: { Label("Setup wizard", systemImage: "wand.and.stars") }
                    .buttonStyle(FilledButton(color: Theme.purple))
            }
            Divider()
            PlacementSection()
            SetupJobStatus()
            Divider()
            SetupTools()
        }
    }
}

/// Where the service runs: move it to a server (Check, Move) or bring it back.
struct PlacementSection: View {
    @ObservedObject private var job = SetupJob.shared
    @State private var host = ""
    @State private var check: (ok: Bool, text: String)?
    @State private var checking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(RelayConfig.remote.map { "The service runs on \($0) (server mode)." } ?? "The service runs on this Mac.",
                  systemImage: RelayConfig.remote == nil ? "laptopcomputer" : "server.rack")
                .font(.body.weight(.semibold))
            if let remote = RelayConfig.remote { serverMode(remote) } else { localMode }
        }
    }

    private var localMode: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Fine if this Mac is usually awake. To keep WhatsApp going while it sleeps, move it to an always on Linux server (a Raspberry Pi, a VPS, a home server). Your WhatsApp session moves with it: no new QR scan.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                TextField("ssh host, e.g. myserver or pi@192.168.1.20", text: $host)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: host) { _, _ in check = nil }
                Button { Task { await runCheck() } } label: {
                    if checking { ProgressView().controlSize(.small) } else { Label("Check", systemImage: "checkmark.shield") }
                }
                .buttonStyle(PillButton(color: Theme.teal)).disabled(trimmedHost.isEmpty || checking || job.running)
                Button { confirmMove() } label: { Label("Move", systemImage: "arrow.right.circle") }
                    .buttonStyle(FilledButton(color: Theme.teal)).disabled(check?.ok != true || job.running)
            }
            if let check {
                Label(check.text, systemImage: check.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(check.ok ? Theme.green : Theme.amber).fixedSize(horizontal: false, vertical: true)
                if !check.ok && check.text.contains("key") {
                    Button { SetupJob.openInTerminal(keySetup(trimmedHost)) } label: { Label("Set up an ssh key in Terminal", systemImage: "key") }
                        .buttonStyle(PillButton(color: Theme.amber))
                        .help("Makes a key if you have none, then ssh-copy-id asks for the server password once.")
                }
            }
            Button { NSWorkspace.shared.open(Project.serverGuide) } label: { Label("Server guide", systemImage: "book") }
                .buttonStyle(PillButton(color: Theme.blue))
        }
    }

    private func serverMode(_ remote: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("To run it on this Mac again, bring it back: the WhatsApp session comes back from \(remote), so there is no new QR scan. The server's service is stopped.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button { confirmBringBack(remote) } label: { Label("Bring back to this Mac", systemImage: "arrow.uturn.left.circle") }
                .buttonStyle(PillButton(color: Theme.teal)).disabled(job.running)
        }
    }

    private var trimmedHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func keySetup(_ host: String) -> String {
        "[ -f ~/.ssh/id_ed25519 ] || ssh-keygen -t ed25519 -N '' -f ~/.ssh/id_ed25519 && ssh-copy-id \(shellQuote(host))"
    }

    /// The installer needs a passwordless ssh login to a Linux server with systemd.
    private func runCheck() async {
        let target = trimmedHost
        checking = true
        defer { checking = false }
        let (code, output) = await Task.detached {
            ServiceControl.run(["-o", "BatchMode=yes", "-o", "ConnectTimeout=15", target,
                                "uname -s; uname -m; [ -d /run/systemd/system ] && echo systemd; . /etc/os-release 2>/dev/null && echo \"$PRETTY_NAME\""],
                               tool: "/usr/bin/ssh")
        }.value
        guard target == trimmedHost else { return }
        let lines = output.split(separator: "\n").map(String.init)
        if code != 0 {
            let lower = output.lowercased()
            if lower.contains("permission denied") {
                check = (false, "\(target) answered but did not take this Mac's ssh key. Set up a key once, then Check again.")
            } else if lower.contains("could not resolve") {
                check = (false, "No such host: \(target). Use a name from ~/.ssh/config, a hostname or user@address.")
            } else {
                check = (false, "Could not reach \(target): \(lines.last ?? "ssh failed")")
            }
        } else if lines.first != "Linux" {
            check = (false, "\(target) runs \(lines.first ?? "?"), not Linux. Server mode needs Linux with systemd.")
        } else if !lines.contains("systemd") {
            check = (false, "\(target) has no systemd (Alpine, WSL or a container?). The service needs it to stay up.")
        } else {
            check = (true, "\(target): \(lines.last ?? "Linux") · \(lines.count > 1 ? lines[1] : "") · systemd. Ready.")
        }
    }

    private func confirmMove() {
        let target = trimmedHost
        guard confirmAlert("Move the service to \(target)?",
                           "Installs Node.js and the relay on \(target) as a systemd service, stops it on this Mac and copies the WhatsApp session across. Codex, Claude and this app then use the server. Takes a few minutes; the app restarts at the end.",
                           "Move") else { return }
        job.run("Moving to \(target)…", Project.installCommand("--server \(shellQuote(target))"), done: "The service now runs on \(target).")
    }

    private func confirmBringBack(_ remote: String) {
        guard confirmAlert("Bring the service back to this Mac?",
                           "Stops the service on \(remote), copies its WhatsApp session here and runs it on this Mac again. Remote access for ChatGPT stops working while the Mac sleeps.",
                           "Bring back") else { return }
        job.run("Bringing it back from \(remote)…", Project.installCommand("--local"), done: "The service runs on this Mac again.")
    }
}

/// What the running (or last) install, move or uninstall is doing.
struct SetupJobStatus: View {
    @ObservedObject private var job = SetupJob.shared

    var body: some View {
        switch job.state {
        case .idle: EmptyView()
        case .running(let title):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.callout.weight(.semibold))
                    Text(job.progress).font(.callout.monospaced()).foregroundStyle(Theme.teal).lineLimit(2)
                }
                Spacer()
                logButton
            }
        case .done(let text):
            HStack { Label(text, systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(Theme.green); Spacer(); logButton }
        case .failed(let text):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label(text, systemImage: "xmark.octagon.fill").font(.callout).foregroundStyle(Theme.red).fixedSize(horizontal: false, vertical: true)
                    Spacer(); logButton
                }
                if let command = job.needsTerminal {
                    Text("The server needs your sudo password once (to install Node.js and keep the service running after logout).")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button { SetupJob.openInTerminal(command) } label: { Label("Run it in Terminal", systemImage: "terminal") }
                        .buttonStyle(PillButton(color: Theme.amber))
                }
            }
        }
    }

    private var logButton: some View {
        Button { NSWorkspace.shared.open(job.log) } label: { Label("Log", systemImage: "doc.text") }
            .buttonStyle(PillButton(color: Theme.slate))
    }
}

/// Install and remove lines to copy, and Uninstall.
struct SetupTools: View {
    @ObservedObject private var job = SetupJob.shared
    @State private var copied: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Install and remove lines, to paste in Terminal or send to someone:").font(.callout.weight(.semibold))
            copyRow("Install on a Mac", Project.installCommand, "laptopcomputer")
            copyRow("Install on a Linux server on its own", Project.serverInstallCommand, "server.rack")
            copyRow("Remove from a Mac (and its server)", Project.uninstallCommand, "trash")
            copyRow("Remove from a Linux server (run it there)", Project.uninstallCommand, "trash.square")
            Text("Add  -s -- --purge  after bash to also unlink WhatsApp and delete its data. On a server, whatsapp-relay uninstall does the same.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button { confirmUninstall() } label: { Label("Uninstall…", systemImage: "trash") }
                    .buttonStyle(PillButton(color: Theme.red)).disabled(job.running)
                Button { NSWorkspace.shared.open(Project.chatGPTGuide) } label: { Label("ChatGPT guide", systemImage: "book") }
                    .buttonStyle(PillButton(color: Theme.blue))
            }
        }
    }

    private func copyRow(_ title: String, _ command: String, _ symbol: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(Theme.teal).frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout.weight(.semibold))
                Text(command).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer()
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
                copied = title
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if copied == title { copied = nil } }
            } label: { Image(systemName: copied == title ? "checkmark" : "doc.on.doc") }
                .buttonStyle(PillButton(color: Theme.teal)).help("Copy: \(command)")
        }
    }

    private func confirmUninstall() {
        let alert = NSAlert()
        alert.messageText = "Uninstall WhatsApp Relay UI?"
        alert.informativeText = "Removes the service\(RelayConfig.remote.map { " (here and on \($0), with its Cloudflare tunnel service)" } ?? ""), this app, the checkout and its entries in Codex, Claude Code and Claude Desktop.\n\nKeep WhatsApp data: a reinstall needs no QR scan.\nDelete everything: unlinks WhatsApp from your phone and deletes the session and message cache. This cannot be undone."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Uninstall, keep WhatsApp data")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Delete everything")
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn: job.run("Uninstalling…", Project.uninstallCommand, done: "Uninstalled.")
        case .alertThirdButtonReturn: job.run("Uninstalling and deleting data…", Project.uninstallCommand + " -s -- --purge --yes", done: "Uninstalled; WhatsApp unlinked.")
        default: break
        }
    }
}

@MainActor
func confirmAlert(_ title: String, _ text: String, _ button: String) -> Bool {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = text
    alert.addButton(withTitle: button)
    alert.addButton(withTitle: "Cancel")
    NSApp.activate(ignoringOtherApps: true)
    return alert.runModal() == .alertFirstButtonReturn
}

// MARK: Wizard

/// Setup, one step at a time: WhatsApp, where it runs, assistant replies, ChatGPT, done.
/// Every step can be skipped; each one uses the same controls as the main window.
struct SetupWizard: View {
    @ObservedObject var model: RelayModel
    @State var step: Step = .whatsapp
    @State private var contentHeight: CGFloat = 300

    /// The window fits each step; only a step taller than the screen scrolls.
    private var maxContentHeight: CGFloat { (NSScreen.main?.visibleFrame.height ?? 900) - 240 }

    enum Step: Int, CaseIterable {
        case whatsapp, location, replies, voice, chatgpt, done
        var title: String {
            switch self {
            case .whatsapp: return "WhatsApp"
            case .location: return "Where it runs"
            case .replies: return "Assistant replies"
            case .voice: return "Voice"
            case .chatgpt: return "ChatGPT"
            case .done: return "Done"
            }
        }
        var symbol: String {
            switch self {
            case .whatsapp: return "qrcode"
            case .location: return "server.rack"
            case .replies: return "sparkles"
            case .voice: return "waveform"
            case .chatgpt: return "globe"
            case .done: return "checkmark.seal"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            stepper.padding(.horizontal, 20).padding(.vertical, 14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(heading).font(.title2.weight(.bold))
                    Text(intro).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    content
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .background(GeometryReader { proxy in
                    Color.clear.preference(key: ContentHeightKey.self, value: proxy.size.height)
                })
            }
            .onPreferenceChange(ContentHeightKey.self) { contentHeight = $0 }
            .frame(height: min(max(contentHeight, 180), maxContentHeight))
            Divider()
            navigation.padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(width: 600)
    }

    private var stepper: some View {
        HStack(spacing: 4) {
            ForEach(Step.allCases, id: \.self) { item in
                Button { step = item } label: {
                    VStack(spacing: 4) {
                        ZStack {
                            Circle().fill(item == step ? Theme.purple : item.rawValue < step.rawValue ? Theme.green : Theme.slate.opacity(0.25))
                                .frame(width: 28, height: 28)
                            Image(systemName: item.rawValue < step.rawValue ? "checkmark" : item.symbol)
                                .font(.caption.weight(.bold)).foregroundStyle(.white)
                        }
                        Text(item.title).font(.caption2.weight(item == step ? .bold : .regular))
                            .foregroundStyle(item == step ? .primary : .secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var heading: String {
        switch step {
        case .whatsapp: return "Link WhatsApp"
        case .location: return "Where should it run?"
        case .replies: return "How the assistant replies"
        case .voice: return "A natural voice for voice notes"
        case .chatgpt: return "ChatGPT and Dot without the Mac"
        case .done: return "All set"
        }
    }

    private var intro: String {
        switch step {
        case .whatsapp: return "The relay acts as a linked device on your phone, like WhatsApp Web. Link one number or several (work, personal)."
        case .location: return "The relay is a small background service. On this Mac it stops while the Mac sleeps; on a Linux server it keeps going."
        case .replies: return "Which number Dot, Codex and Claude send from, which numbers they never send from, and how replies are signed."
        case .voice: return "Optional. Voice notes from the assistant are spoken by a cloud voice (Together AI or OpenAI). Add a key, pick a voice and a style, and play a sample."
        case .chatgpt: return "Optional. Lets ChatGPT (and Dot) reach the relay on your server directly over https, so it works with the Mac asleep. Codex, Claude Code and Claude Desktop need nothing here."
        case .done: return "You can come back to this wizard any time: Set up in the menu, or the wrench."
        }
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case .whatsapp: whatsapp
        case .location:
            PlacementSection()
            SetupJobStatus()
        case .replies:
            if model.accounts.contains(where: \.hasCreds) {
                AssistantCard(model: model)
            } else {
                notYet("Link WhatsApp first", back: .whatsapp)
            }
        case .voice:
            if model.accounts.contains(where: \.hasCreds) {
                VoiceCard()
            } else {
                notYet("Link WhatsApp first", back: .whatsapp)
            }
        case .chatgpt:
            if RelayConfig.remote != nil {
                RemoteAccessCard()
                Button { NSWorkspace.shared.open(Project.chatGPTGuide) } label: { Label("Step-by-step guide with screenshots", systemImage: "book") }
                    .buttonStyle(PillButton(color: Theme.blue))
            } else {
                notYet("This needs the relay on a server (step 2). On this Mac, ChatGPT and Dot already reach it through the Mac while it is awake.", back: .location)
            }
        case .done: done
        }
    }

    private var whatsapp: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(model.accounts) { account in
                HStack(spacing: 10) {
                    Image(systemName: account.status == "connected" ? "checkmark.circle.fill" : account.hasCreds ? "exclamationmark.circle.fill" : "circle.dashed")
                        .foregroundStyle(account.status == "connected" ? Theme.green : account.hasCreds ? Theme.amber : Theme.slate)
                        .font(.title3)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(account.label).font(.callout.weight(.semibold))
                        Text(account.user.map { RelayModel.prettyUser($0) } ?? (account.hasCreds ? account.status.capitalized : "Not linked yet"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if account.status != "connected" {
                        Button { AppDelegate.shared?.showWindow() } label: { Label(account.hasCreds ? "Fix" : "Link with QR code", systemImage: "qrcode") }
                            .buttonStyle(FilledButton(color: Theme.teal))
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.slate.opacity(0.08)))
            }
            if model.accounts.isEmpty {
                Label(model.serviceError ?? "Waiting for the service…", systemImage: "hourglass").font(.callout).foregroundStyle(.secondary)
            }
            if model.accounts.first(where: \.main)?.hasCreds == true {
                Button { AppDelegate.shared?.showAddAccount() } label: { Label("Add another number", systemImage: "plus.circle") }
                    .buttonStyle(PillButton(color: Theme.teal))
            }
        }
    }

    private var done: some View {
        VStack(alignment: .leading, spacing: 12) {
            summaryRow("qrcode", "\(model.accounts.filter { $0.status == "connected" }.count) of \(model.accounts.count) WhatsApp number(s) connected")
            summaryRow("server.rack", RelayConfig.remote.map { "Runs on \($0)" } ?? "Runs on this Mac")
            summaryRow("sparkles", model.assistantSummary ?? "Assistant replies: default")
            Text("Quit and reopen the ChatGPT app, Claude Code and Claude Desktop once so they load WhatsApp Relay.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Divider()
            SetupTools()
            SetupJobStatus()
        }
    }

    private func summaryRow(_ symbol: String, _ text: String) -> some View {
        Label(text, systemImage: symbol).font(.callout.weight(.semibold))
    }

    private func notYet(_ text: String, back: Step) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(text, systemImage: "info.circle").font(.callout).fixedSize(horizontal: false, vertical: true)
            Button { step = back } label: { Label("Go to \(back.title)", systemImage: "arrow.left") }
                .buttonStyle(PillButton(color: Theme.teal))
        }
    }

    private var navigation: some View {
        HStack {
            if step != .whatsapp {
                Button { step = Step(rawValue: step.rawValue - 1)! } label: { Label("Back", systemImage: "chevron.left") }
                    .buttonStyle(PillButton(color: Theme.slate))
            }
            Spacer()
            Text("Step \(step.rawValue + 1) of \(Step.allCases.count)").font(.caption).foregroundStyle(.secondary)
            Spacer()
            if step == .done {
                Button { SetupWindow.close() } label: { Text("Finish") }
                    .buttonStyle(FilledButton(color: Theme.purple))
            } else {
                Button { step = Step(rawValue: step.rawValue + 1)! } label: { Label(step == .chatgpt || step == .location || step == .voice ? "Next (or skip)" : "Next", systemImage: "chevron.right") }
                    .buttonStyle(FilledButton(color: Theme.purple))
            }
        }
    }
}

/// The setup wizard in its own window: Set up in the menu, the wrench, About.
@MainActor
enum SetupWindow {
    private static var window: NSWindow?

    static func show(at step: SetupWizard.Step = .whatsapp) {
        guard let model = AppDelegate.shared?.model else { return }
        for panel in NSApp.windows where panel.className.contains("MenuBarExtra") && panel.isVisible {
            panel.close()
        }
        window?.close()
        let hosting = NSHostingController(rootView: SetupWizard(model: model, step: step))
        hosting.sizingOptions = [.preferredContentSize]
        let w = NSWindow(contentViewController: hosting)
        w.title = "WhatsApp Relay Setup"
        w.styleMask = [.titled, .closable, .miniaturizable]
        w.isReleasedWhenClosed = false
        w.center()
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    static func close() { window?.close() }
}
