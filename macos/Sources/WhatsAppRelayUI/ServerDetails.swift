import SwiftUI

/// The account card's "where it runs" pill: click for the server details.
struct RelayKindButton: View {
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            Pill(text: RelayConfig.kindLabel, symbol: RelayConfig.kindSymbol, color: Theme.slate)
        }
        .buttonStyle(.plain)
        .help("\(RelayConfig.kindHelp) Click for server details.")
        .popover(isPresented: $showing, arrowEdge: .bottom) { ServerDetailsView() }
    }
}

/// How this Mac reaches the server: `ssh -G <alias>` resolved.
struct SSHRoute {
    let alias: String
    let hostName: String
    let port: String
    let user: String
    let via: String?

    static func resolve(_ alias: String) async -> SSHRoute {
        let (_, out) = await Task.detached { ServiceControl.run(["-G", alias], tool: "/usr/bin/ssh") }.value
        var fields: [String: String] = [:]
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            if parts.count == 2, fields[parts[0]] == nil { fields[parts[0]] = parts[1] }
        }
        let proxy = (fields["proxycommand"] ?? "").lowercased()
        var via: String?
        if proxy.contains("cloudflared") || proxy.contains("cf-ssh") {
            via = proxy.contains("nc ") ? "LAN when at home, otherwise Cloudflare Access" : "Cloudflare Access"
        } else if !proxy.isEmpty && proxy != "none" {
            via = "ProxyCommand"
        } else if let jump = fields["proxyjump"], jump != "none" {
            via = "jump host \(jump)"
        }
        return SSHRoute(alias: alias, hostName: fields["hostname"] ?? alias, port: fields["port"] ?? "22",
                        user: fields["user"] ?? "", via: via)
    }
}

struct ServerDetailsView: View {
    @State private var info: SystemInfo?
    @State private var route: SSHRoute?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                SymbolTile(symbol: RelayConfig.kindSymbol, color: Theme.slate, size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Server Details").font(.headline)
                    Text(RelayConfig.kindLabel).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(PillButton(color: Theme.blue)).help("Refresh")
            }

            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(Theme.red).fixedSize(horizontal: false, vertical: true)
            }

            if let info {
                section("Machine") {
                    row("Host", info.hostname)
                    row("Model", info.model)
                    row("OS", info.os)
                    row("Kernel", "\(info.kernel) · \(info.arch)")
                    row("CPU", [info.cpu.model, "\(info.cpu.count) cores"].compactMap { $0 }.joined(separator: " · "))
                    row("Memory", "\(Self.bytes(info.memory.totalBytes - info.memory.freeBytes)) used of \(Self.bytes(info.memory.totalBytes))")
                    if let disk = info.disk {
                        row("Disk", "\(Self.bytes(disk.freeBytes)) free of \(Self.bytes(disk.totalBytes))")
                    }
                    row("Load", info.loadAverage.map { String(format: "%.2f", $0) }.joined(separator: "  "))
                    row("Temperature", info.temperatureC.map { String(format: "%.1f °C", $0) })
                    row("Up", Self.duration(info.uptimeSeconds))
                    row("Time zone", info.timezone)
                }
                section("Network") {
                    ForEach(info.addresses, id: \.self) { addr in
                        row(addr.interface, addr.address)
                    }
                    if info.addresses.isEmpty { row("Addresses", "none") }
                    if let route {
                        row("Reached by", "ssh \(route.alias) → \(route.user.isEmpty ? "" : "\(route.user)@")\(route.hostName):\(route.port)")
                        row("Route", route.via)
                        row("Tunnel", "127.0.0.1:\(RelayConfig.port) (\(RelayConfig.tunnelLabel))")
                    }
                }
                section("Relay service") {
                    row("Version", [info.relay.version.map { "v\($0)" }, info.relay.commit].compactMap { $0 }.joined(separator: " · "))
                    row("Process", "pid \(info.relay.pid) · up \(Self.duration(info.relay.uptimeSeconds))")
                    row("User", info.relay.user)
                    row("Node", info.node)
                    row("Data", info.relay.dataDir)
                }
            } else if error == nil {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Asking \(RelayConfig.whereLabel)…").foregroundStyle(.secondary) }
            }
        }
        .padding(16)
        .frame(width: 400)
        .task { await load() }
    }

    private func load() async {
        error = nil
        if let host = RelayConfig.remote, route == nil { route = await SSHRoute.resolve(host) }
        do {
            info = try await RelayClient().system()
        } catch RelayError.http(404, _) {
            error = "The relay on \(RelayConfig.whereLabel) is older than this app; update it to see details."
        } catch {
            self.error = error.localizedDescription
        }
    }

    @ViewBuilder private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased()).font(.caption2.weight(.bold)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) { content() }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.slate.opacity(0.08)))
        }
    }

    @ViewBuilder private func row(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(label).foregroundStyle(.secondary).frame(width: 92, alignment: .leading)
                Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .font(.callout)
        }
    }

    static func bytes(_ n: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .memory)
    }

    static func duration(_ seconds: Double) -> String {
        let f = DateComponentsFormatter()
        f.allowedUnits = seconds >= 86400 ? [.day, .hour] : seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        f.unitsStyle = .abbreviated
        return f.string(from: seconds) ?? "\(Int(seconds))s"
    }
}
