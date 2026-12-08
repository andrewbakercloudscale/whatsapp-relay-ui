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
        VStack(alignment: .leading, spacing: 4) {
            Text("Connector URL").font(.callout.weight(.semibold))
            HStack(spacing: 6) {
                Text(connector).font(.callout.monospaced()).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(connector, forType: .string)
                    copied = true
                } label: { Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") }
                    .buttonStyle(PillButton(color: Theme.teal))
            }
            Text("In ChatGPT: Settings → Connectors (or Plugins) → add a custom MCP server with this URL and OAuth. "
                 + "ChatGPT then opens a page asking for a pairing code.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }

        HStack(spacing: 8) {
            Button { Task { await pair() } } label: { Label("Pairing code", systemImage: "key.fill") }
                .buttonStyle(FilledButton(color: Theme.teal)).disabled(busy)
            if let code {
                Text("\(code.code.prefix(4)) \(code.code.suffix(4))")
                    .font(.title3.monospaced().weight(.bold)).textSelection(.enabled)
                Text("10 minutes, 5 tries").font(.caption).foregroundStyle(.secondary)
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
