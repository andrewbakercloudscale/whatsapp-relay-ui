import AppKit
import SwiftUI

/// `whatsapp-relay remote status --json` on the server.
struct RemoteAccessStatus: Decodable {
    struct Client: Decodable, Identifiable {
        let id: String
        let name: String
        let redirect: String?
        let lastSeen: String?
    }
    let enabled: Bool
    let publicUrl: String?
    let connector: String?
    let clients: [Client]
    /// The code that works right now (expiry and tries only); nil when none does. Older servers omit it.
    struct Pairing: Decodable { let expiresAt: String; let attemptsLeft: Int }
    let pairing: Pairing?
}

private struct PairingCode: Decodable {
    let code: String
    let expiresAt: String
}

/// Lets a cloud assistant (ChatGPT / Dot) use WhatsApp on the server directly, so it keeps
/// working when this Mac is asleep or offline. Server mode only: the Mac has nothing to publish.
struct RemoteAccessCard: View {
    @State private var status: RemoteAccessStatus?
    @State private var error: String?
    @State private var busy = false
    @State private var address = ""
    @State private var code: PairingCode?
    @State private var copied = false
    /// The guided "Connect ChatGPT" flow is open: a live code, polling until a sign-in lands.
    @State private var connecting = false
    @State private var knownClients: Set<String> = []
    @State private var connected: String?
    @State private var now = Date()
    /// Our code stopped working because another was made (the Pi command, another Mac).
    @State private var replaced = false
    @State private var cloudflareHost = ""
    @State private var cloudflare = CloudflareRun()

    struct CloudflareRun {
        var running = false
        var progress: String?
        var failed = false
        var login: URL?
    }

    var body: some View {
        Card(title: "Remote access for ChatGPT / Dot", symbol: "globe", tint: Theme.teal) {
            Text("Dot normally reaches WhatsApp through this Mac, so it stops when the Mac sleeps or goes offline. "
                 + "With remote access on, ChatGPT talks to the relay on \(RelayConfig.remote ?? "the server") directly.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            if let status {
                if status.enabled, let connector = status.connector {
                    enabled(status, connector: connector)
                } else {
                    disabled
                }
            } else if error == nil {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Asking the server…").font(.callout).foregroundStyle(.secondary) }
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(Theme.red).fixedSize(horizontal: false, vertical: true)
            }
        }
        .task { await load() }
    }

    private var disabled: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("ChatGPT needs a public https address for the server. With a domain on Cloudflare (free plan is fine), this sets it up: it installs cloudflared on the server, opens Cloudflare's login in your browser once, makes a tunnel and DNS name, and turns remote access on.")
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                TextField("wa-mcp.yourdomain.com", text: $cloudflareHost).textFieldStyle(.roundedBorder)
                Button { startCloudflare() } label: { Label("Set up with Cloudflare", systemImage: "cloud") }
                    .buttonStyle(FilledButton(color: Theme.teal))
                    .disabled(busy || cloudflare.running || !cloudflareHost.contains("."))
            }
            if cloudflare.running || cloudflare.progress != nil {
                HStack(spacing: 6) {
                    if cloudflare.running { ProgressView().controlSize(.small) }
                    Text(cloudflare.progress ?? "").font(.caption.monospaced())
                        .foregroundStyle(cloudflare.failed ? Theme.red : Theme.teal).lineLimit(3)
                }
                if let login = cloudflare.login, cloudflare.running {
                    Button { NSWorkspace.shared.open(login) } label: { Label("Open Cloudflare login again", systemImage: "safari") }
                        .buttonStyle(PillButton(color: Theme.amber))
                    Text("Pick the domain in the browser and click Authorize; this continues by itself.").font(.caption).foregroundStyle(.secondary)
                }
            }
            DisclosureGroup("Already have an https address for port 47322?") {
                HStack(spacing: 6) {
                    TextField("https://wa-mcp.example.com", text: $address).textFieldStyle(.roundedBorder)
                    Button { Task { await run("remote enable \(shellQuote(address))") } } label: { Label("Turn on", systemImage: "power") }
                        .buttonStyle(FilledButton(color: Theme.teal))
                        .disabled(busy || !address.hasPrefix("https://"))
                }
                .padding(.top, 4)
            }
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
    }

    /// `whatsapp-relay remote cloudflare <host>` over ssh, read line by line: `OPEN:` is the
    /// Cloudflare login to show in the browser, `CONNECTOR:` the finished address.
    private func startCloudflare() {
        guard let remote = RelayConfig.remote else { return }
        let host = cloudflareHost.trimmingCharacters(in: .whitespacesAndNewlines)
        cloudflare = CloudflareRun(running: true, progress: "Connecting to \(remote)…")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=30", remote,
                             ".local/bin/whatsapp-relay remote cloudflare \(shellQuote(host)) 2>&1"]
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        var buffer = ""
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            buffer += text
            while let newline = buffer.firstIndex(of: "\n") {
                let line = String(buffer[..<newline]).trimmingCharacters(in: .whitespaces)
                buffer = String(buffer[buffer.index(after: newline)...])
                Task { @MainActor in handleCloudflareLine(line) }
            }
        }
        process.terminationHandler = { finished in
            pipe.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor in
                cloudflare.running = false
                if finished.terminationStatus != 0 {
                    cloudflare.failed = true
                    if cloudflare.progress?.hasPrefix("ERROR") != true {
                        cloudflare.progress = "Stopped (exit \(finished.terminationStatus)). \(cloudflare.progress ?? "")"
                    }
                }
                await load()
            }
        }
        do { try process.run() } catch { cloudflare = CloudflareRun(progress: error.localizedDescription, failed: true) }
    }

    private func handleCloudflareLine(_ line: String) {
        if line.hasPrefix("OPEN:"), let url = URL(string: line.dropFirst(5).trimmingCharacters(in: .whitespaces)) {
            cloudflare.login = url
            cloudflare.progress = "Waiting for you to authorize in Cloudflare…"
            NSWorkspace.shared.open(url)
        } else if line.hasPrefix("CONNECTOR:") {
            cloudflare.progress = "Ready: \(line.dropFirst(10).trimmingCharacters(in: .whitespaces))"
        } else if line.hasPrefix("==>") {
            cloudflare.progress = String(line.dropFirst(4))
        } else if line.hasPrefix("ERROR") {
            cloudflare.progress = line
            cloudflare.failed = true
        }
    }

    @ViewBuilder
    private func enabled(_ status: RemoteAccessStatus, connector: String) -> some View {
        if connecting {
            connectSteps(connector)
        } else if let connected {
            Label("\(connected) is connected. In a ChatGPT chat, type @WhatsApp Relay or pick it under +.", systemImage: "checkmark.circle.fill")
                .font(.callout.weight(.semibold)).foregroundStyle(Theme.green).fixedSize(horizontal: false, vertical: true)
        } else {
            HStack(spacing: 8) {
                Button { startConnect(connector, status) } label: { Label("Connect ChatGPT", systemImage: "link.badge.plus") }
                    .buttonStyle(FilledButton(color: Theme.teal)).disabled(busy)
                    .help("Opens ChatGPT's connector settings, copies the address, and shows the pairing code when ChatGPT asks for it.")
                Text("Takes about a minute, once per ChatGPT account.").font(.caption).foregroundStyle(.secondary)
            }
        }

        if status.clients.isEmpty {
            Text("No assistant signed in yet.").font(.callout).foregroundStyle(.secondary)
        } else {
            ForEach(status.clients) { client in
                HStack {
                    Label("\(client.name)\(client.redirect.flatMap { URL(string: $0)?.host }.map { " · \($0)" } ?? "") is signed in",
                          systemImage: "checkmark.seal.fill")
                        .font(.callout).foregroundStyle(Theme.green)
                    Spacer()
                    Button { Task { await run("remote signout \(shellQuote(client.id))") } } label: { Text("Sign out") }
                        .buttonStyle(PillButton(color: Theme.slate)).disabled(busy)
                        .help("Only this assistant loses access (\(client.id)).")
                }
            }
        }

        HStack(spacing: 8) {
            Button { Task { await run("remote signout") } } label: { Label("Sign out all", systemImage: "person.crop.circle.badge.xmark") }
                .buttonStyle(PillButton(color: Theme.red)).disabled(busy || status.clients.isEmpty)
                .help("Every assistant loses access and needs a new pairing code.")
            Button { Task { await run("remote disable") } } label: { Label("Turn off", systemImage: "power") }
                .buttonStyle(PillButton(color: Theme.slate)).disabled(busy)
            if busy { ProgressView().controlSize(.small) }
        }
    }

    private func connectSteps(_ connector: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("ChatGPT's Plugins page is open in your browser. There:").font(.callout.weight(.semibold))
                Spacer()
                Button { NSWorkspace.shared.open(Project.chatGPTGuide) } label: { Label("Step-by-step guide", systemImage: "book") }
                    .buttonStyle(PillButton(color: Theme.slate)).help("The guide with screenshots, on GitHub")
            }
            step(1, "Add (top right) → Add custom MCP server.")
            step(2, "Name: WhatsApp Relay. Authentication: OAuth (leave the advanced OAuth settings alone).")
            HStack(spacing: 6) {
                step(3, "Server URL (already copied):")
                Text(connector).font(.caption.monospaced()).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                Button { copy(connector) } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc") }
                    .buttonStyle(PillButton(color: Theme.teal)).help("Copy the connector URL")
            }
            step(4, "Tick \"I understand and want to continue\" → Create as a plugin. A page opens asking for this code:")
            HStack(spacing: 10) {
                if let code {
                    Text("\(code.code.prefix(4)) \(code.code.suffix(4))")
                        .font(.title2.monospaced().weight(.bold)).textSelection(.enabled)
                    Button { copy(code.code) } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(PillButton(color: Theme.teal)).help("Copy the code")
                    Text(remaining(code)).font(.caption).foregroundStyle(.secondary)
                } else if replaced {
                    Text("A newer code was made elsewhere (on the server), so this one stopped working. Use that one, or:")
                        .font(.caption).foregroundStyle(Theme.amber).fixedSize(horizontal: false, vertical: true)
                    Button { replaced = false; Task { await pair() } } label: { Label("New code", systemImage: "arrow.clockwise") }
                        .buttonStyle(PillButton(color: Theme.teal))
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Waiting for ChatGPT to sign in… a new code appears when this one runs out.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button { connecting = false } label: { Text("Cancel") }.buttonStyle(PillButton(color: Theme.slate))
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.teal.opacity(0.08)))
        .task(id: connecting) { await watchConnect() }
    }

    private func step(_ number: Int, _ text: String) -> some View {
        Text("\(number). \(text)").font(.callout).fixedSize(horizontal: false, vertical: true)
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copied = true
    }

    private func expiry(_ code: PairingCode) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: code.expiresAt) ?? ISO8601DateFormatter().date(from: code.expiresAt)
    }

    private func remaining(_ code: PairingCode) -> String {
        guard let end = expiry(code) else { return "valid 10 minutes" }
        let seconds = max(0, Int(end.timeIntervalSince(now)))
        return String(format: "valid %d:%02d", seconds / 60, seconds % 60)
    }

    private func startConnect(_ connector: String, _ status: RemoteAccessStatus) {
        copy(connector)
        knownClients = Set(status.clients.map(\.id))
        connected = nil
        code = nil
        replaced = false
        connecting = true
        if let url = URL(string: "https://chatgpt.com/plugins") { NSWorkspace.shared.open(url) }
    }

    /// While the flow is open: keep a valid code on screen and watch for a new sign-in.
    private func watchConnect() async {
        guard connecting else { return }
        var lastPoll = Date.distantPast
        while connecting && !Task.isCancelled {
            now = Date()
            if !replaced && (code == nil || (code.flatMap(expiry).map { $0.timeIntervalSince(now) < 5 } ?? false)) {
                await pair()
            }
            if now.timeIntervalSince(lastPoll) >= 4 {
                lastPoll = now
                await load()
                if let fresh = status?.clients.first(where: { !knownClients.contains($0.id) }) {
                    connected = fresh.name
                    connecting = false
                    code = nil
                    return
                }
                // The code on screen must be the one the server takes. A code made elsewhere
                // replaces ours: say so rather than show a dead code. Used up or expired: make another.
                if let shown = code, let status {
                    if let live = status.pairing {
                        if live.expiresAt != shown.expiresAt { code = nil; replaced = true }
                    } else if !replaced {
                        await pair()
                    }
                }
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    // MARK: Server calls (ssh, `whatsapp-relay remote ... --json`)

    private func call(_ command: String) async -> (Int32, String) {
        await Task.detached { ServiceControl.remote("\(command) --json") }.value
    }

    private func load() async {
        let (code, output) = await call("remote status")
        if code == 0, let data = output.data(using: .utf8), let decoded = try? JSONDecoder().decode(RemoteAccessStatus.self, from: data) {
            status = decoded
            error = nil
        } else {
            error = output.contains("usage:") || output.contains("remote-cli")
                ? "The server is too old for this. Update it: About → Update now."
                : "Could not ask the server: \(ServiceControl.explainSSHFailure(output))"
        }
    }

    private func run(_ command: String) async {
        busy = true
        let (code, output) = await call(command)
        if code != 0 { error = jsonError(output) ?? output }
        if command.hasPrefix("remote signout") || command.hasPrefix("remote disable") { self.code = nil }
        await load()
        busy = false
    }

    private func pair() async {
        busy = true
        let (code, output) = await call("remote pair")
        if code == 0, let data = output.data(using: .utf8), let decoded = try? JSONDecoder().decode(PairingCode.self, from: data) {
            self.code = decoded
            error = nil
        } else {
            error = jsonError(output) ?? output
        }
        busy = false
    }

    private func jsonError(_ output: String) -> String? {
        guard let data = output.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["error"] as? String
    }
}

/// One shell word, for commands run by bash or over ssh.
func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
