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
            Text("1. Publish the server's port 47322 at an https address (for example a Cloudflare tunnel route to http://localhost:47322).")
            Text("2. Enter that address and turn it on.")
            HStack(spacing: 6) {
                TextField("https://wa-mcp.example.com", text: $address).textFieldStyle(.roundedBorder)
                Button { Task { await run("remote enable \(shellQuote(address))") } } label: { Label("Turn on", systemImage: "power") }
                    .buttonStyle(FilledButton(color: Theme.teal))
                    .disabled(busy || !address.hasPrefix("https://"))
            }
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func enabled(_ status: RemoteAccessStatus, connector: String) -> some View {
        if connecting {
            connectSteps(connector)
        } else if let connected {
            Label("\(connected) is connected. In a ChatGPT chat: + → Developer mode → WhatsApp Relay.", systemImage: "checkmark.circle.fill")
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
                Label("\(client.name)\(client.redirect.flatMap { URL(string: $0)?.host }.map { " · \($0)" } ?? "") is signed in",
                      systemImage: "checkmark.seal.fill")
                    .font(.callout).foregroundStyle(Theme.green)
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
            Text("ChatGPT is open in your browser. There:").font(.callout.weight(.semibold))
            step(1, "Settings → Apps & Connectors → Advanced: turn on Developer mode.")
            step(2, "Apps & Connectors → Create. Name: WhatsApp Relay. Authentication: OAuth (leave client ID and secret empty).")
            HStack(spacing: 6) {
                step(3, "MCP server URL (already copied):")
                Text(connector).font(.caption.monospaced()).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                Button { copy(connector) } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc") }
                    .buttonStyle(PillButton(color: Theme.teal)).help("Copy the connector URL")
            }
            step(4, "Tick \"I trust this application\" → Create. A page opens asking for this code:")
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
        if let url = URL(string: "https://chatgpt.com/#settings/Connectors") { NSWorkspace.shared.open(url) }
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

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
