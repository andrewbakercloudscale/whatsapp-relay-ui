import Foundation

/// Settings baked into Info.plist by install-macos.sh, overridable with `defaults write`.
enum RelayConfig {
    static func string(_ key: String, fallback: String) -> String {
        if let value = UserDefaults.standard.string(forKey: key), !value.isEmpty { return value }
        if let value = Bundle.main.object(forInfoDictionaryKey: key) as? String, !value.isEmpty { return value }
        return fallback
    }

    static var dataDir: URL {
        URL(fileURLWithPath: string("WARelayDataDir", fallback: NSHomeDirectory() + "/Library/Application Support/WhatsAppRelayUI"))
    }

    static var launchdLabel: String { string("WARelayLaunchdLabel", fallback: "com.andrewbaker.whatsapp-relay.host") }
    static var port: Int { Int(string("WARelayPort", fallback: "47321")) ?? 47321 }
    static var tokenFile: URL { dataDir.appendingPathComponent("relay-host.token") }
    static var logFile: URL { dataDir.appendingPathComponent("relay-host.log") }

    /// The ssh host running the service (server mode, `install-macos.sh --server`), or nil when it runs on this Mac.
    static var remote: String? {
        let value = string("WARelayRemote", fallback: "").trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }
    static var tunnelLabel: String { string("WARelayTunnelLabel", fallback: "com.andrewbaker.whatsapp-relay.tunnel") }
    /// Where the service runs, for labels: "this Mac" or the ssh host.
    static var whereLabel: String { remote ?? "this Mac" }

    /// Where the relay service runs, shown on every account card.
    enum Kind { case local, server(String), cloudflare }
    /// `WARelayKind` = cloudflare marks a Cloudflare-hosted relay; otherwise an ssh host means a Linux server (server mode).
    static var kind: Kind {
        if string("WARelayKind", fallback: "") == "cloudflare" { return .cloudflare }
        if let remote { return .server(remote) }
        return .local
    }
    static var kindLabel: String {
        switch kind {
        case .local: return "Local relay"
        case .server(let host): return "Server relay · \(host)"
        case .cloudflare: return "Cloudflare relay"
        }
    }
    static var kindSymbol: String {
        switch kind {
        case .local: return "laptopcomputer"
        case .server: return "server.rack"
        case .cloudflare: return "cloud.fill"
        }
    }
    static var kindHelp: String {
        switch kind {
        case .local: return "The relay runs on this Mac (launchd). It stops when the Mac sleeps."
        case .server(let host): return "The relay runs on \(host) and keeps going when this Mac sleeps; reached through an ssh tunnel."
        case .cloudflare: return "The relay runs on Cloudflare and keeps going when this Mac sleeps."
        }
    }
}

/// GET /v1/system: the machine the relay host runs on.
struct SystemInfo: Decodable {
    struct CPU: Decodable { let count: Int; let model: String? }
    struct Memory: Decodable { let totalBytes: Double; let freeBytes: Double }
    struct Disk: Decodable { let freeBytes: Double; let totalBytes: Double }
    struct Address: Decodable, Hashable { let interface: String; let family: String; let address: String }
    struct Relay: Decodable { let pid: Int; let uptimeSeconds: Double; let user: String?; let dataDir: String?; let version: String?; let commit: String? }
    let hostname: String
    let os: String
    let kernel: String
    let arch: String
    let model: String?
    let cpu: CPU
    let memory: Memory
    let loadAverage: [Double]
    let uptimeSeconds: Double
    let temperatureC: Double?
    let disk: Disk?
    let addresses: [Address]
    let timezone: String?
    let node: String
    let relay: Relay
}

struct HostEvent: Decodable, Hashable {
    let at: String
    let kind: String
    let detail: String?
    /// Account id the event is about; nil for service-wide events.
    let account: String?
}

struct DisconnectInfo: Decodable, Hashable {
    let code: Int?
    let label: String?
    let at: String?
}

struct LastMessage: Decodable, Hashable {
    let at: String
    let chatName: String
    let isGroup: Bool
    let from: String
    let preview: String
    let live: Bool
}

/// One linked WhatsApp account (phone number) and its connection.
struct AccountStatus: Decodable, Identifiable, Hashable {
    let id: String
    let label: String
    let main: Bool
    let status: String
    let health: String
    let user: String?
    let userName: String?
    let hasCreds: Bool
    let connectedAt: String?
    let lastDisconnect: DisconnectInfo?
    let qr: String?
    let qrExpiresAt: String?
    let recentChatCount: Int?
    let lastMessage: LastMessage?
    let lastActivityAt: String?
}

struct HostStatus: Decodable {
    let pid: Int
    // Main account, kept at the top level by the host for older clients.
    let status: String
    let health: String
    let user: String?
    let userName: String?
    let hasCreds: Bool
    let connectedAt: String?
    let lastDisconnect: DisconnectInfo?
    let qr: String?
    let qrExpiresAt: String?
    let recentChatCount: Int?
    let lastMessage: LastMessage?
    let lastActivityAt: String?

    let overallHealth: String?
    let accounts: [AccountStatus]?
    let blockedBy: String?
    let hostStartedAt: String?
    let events: [HostEvent]

    /// Every account, main first; a host from before multi-account reports just one.
    var allAccounts: [AccountStatus] {
        if let accounts, !accounts.isEmpty { return accounts }
        return [AccountStatus(id: "main", label: "Main", main: true, status: status, health: health, user: user,
                              userName: userName, hasCreds: hasCreds, connectedAt: connectedAt,
                              lastDisconnect: lastDisconnect, qr: qr, qrExpiresAt: qrExpiresAt,
                              recentChatCount: recentChatCount, lastMessage: lastMessage, lastActivityAt: lastActivityAt)]
    }
}

enum RelayError: LocalizedError {
    case serviceDown(String)
    case http(Int, String)

    var errorDescription: String? {
        switch self {
        case .serviceDown(let why):
            if let remote = RelayConfig.remote { return "Can't reach the relay on \(remote) (\(why)). Is the server up and the tunnel connected?" }
            return "Relay service is not running (\(why))."
        case .http(let code, let message): return message.isEmpty ? "Relay host error \(code)" : message
        }
    }
}

/// Talks to relay-host.mjs on 127.0.0.1 with the bearer token from its data dir.
struct RelayClient {
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        return URLSession(configuration: config)
    }()

    func status() async throws -> HostStatus { try await call("GET", "/v1/status") }
    func connect(_ id: String) async throws -> HostStatus { try await call("POST", "/v1/accounts/\(escape(id))/connect") }
    func reconnect(_ id: String) async throws -> HostStatus { try await call("POST", "/v1/accounts/\(escape(id))/reconnect") }
    func disconnect(_ id: String) async throws -> HostStatus { try await call("POST", "/v1/accounts/\(escape(id))/disconnect") }
    func addAccount(label: String) async throws -> HostStatus { try await call("POST", "/v1/accounts", body: ["label": label]) }
    func renameAccount(_ id: String, label: String) async throws -> HostStatus {
        try await call("PATCH", "/v1/accounts/\(escape(id))", body: ["label": label])
    }
    func removeAccount(_ id: String) async throws -> HostStatus { try await call("DELETE", "/v1/accounts/\(escape(id))") }
    func takeOver() async throws -> HostStatus { try await call("POST", "/v1/takeover") }
    func system() async throws -> SystemInfo { try await call("GET", "/v1/system") }
    func assistant() async throws -> AssistantSettings { try await call("GET", "/v1/assistant") }
    func saveAssistant(_ change: [String: Any]) async throws -> AssistantSettings {
        try await call("PUT", "/v1/assistant", body: change)
    }

    func voice() async throws -> VoiceSettings { try await call("GET", "/v1/tts") }
    func saveVoice(_ change: [String: Any]) async throws -> VoiceSettings { try await call("PUT", "/v1/tts", body: change) }
    func previewVoice(_ request: [String: Any]) async throws -> VoicePreview { try await call("POST", "/v1/tts/preview", body: request) }

    private func escape(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? id
    }

    private func call<T: Decodable>(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> T {
        guard let token = try? String(contentsOf: RelayConfig.tokenFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty
        else { throw RelayError.serviceDown("no token file yet") }

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(RelayConfig.port)\(path)")!)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw RelayError.serviceDown(error.localizedDescription)
        }

        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw RelayError.http(code, message ?? "unexpected response")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

/// launchd control for the host process.
enum ServiceControl {
    @discardableResult
    static func run(_ args: [String], tool: String = "/bin/launchctl") -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = args
        // ssh's ProxyCommand may need Homebrew tools (cloudflared); apps get a bare PATH.
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return (-1, error.localizedDescription) }
        process.waitUntilExit()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (process.terminationStatus, output)
    }

    static var target: String { "gui/\(getuid())/\(RelayConfig.launchdLabel)" }
    static var plist: String { NSHomeDirectory() + "/Library/LaunchAgents/\(RelayConfig.launchdLabel).plist" }

    /// Run the server's `whatsapp-relay` command over ssh.
    static func remote(_ command: String) -> (Int32, String) {
        guard let host = RelayConfig.remote else { return (-1, "not in server mode") }
        return run(["-o", "BatchMode=yes", "-o", "ConnectTimeout=30", host, ".local/bin/whatsapp-relay \(command)"], tool: "/usr/bin/ssh")
    }

    /// Turn cloudflared/ssh noise into a sentence. "connection reset by peer" on :443 plus
    /// "Connection closed by UNKNOWN port 65535" means this Mac never reached Cloudflare's edge
    /// (a flaky hotspot or captive portal): the server was not asked anything, so it is not down.
    static func explainSSHFailure(_ output: String) -> String {
        let raw = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = raw.lowercased()
        if lower.contains("connection reset by peer") || lower.contains("port 65535") || lower.contains("i/o timeout")
            || lower.contains("no such host") || lower.contains("network is unreachable") {
            return "this Mac's network dropped the connection to Cloudflare before it reached the server. "
                + "Check the Wi-Fi or hotspot; the tunnel reconnects on its own once traffic flows."
        }
        if lower.contains("permission denied") { return "the server refused the ssh key (\(raw))" }
        return raw
    }

    /// Restart the host, loading the agent first if it was booted out.
    static func restart() -> String? {
        if let host = RelayConfig.remote {
            let (code, output) = remote("restart")
            // Reconnect the tunnel too: a stale one is the usual reason for "can't reach".
            Task { @MainActor in AppTunnel.shared.restart() }
            return code == 0 ? nil : "Restart on \(host) failed: \(explainSSHFailure(output))"
        }
        let (code, output) = run(["kickstart", "-k", target])
        if code == 0 { return nil }
        let (bootCode, bootOutput) = run(["bootstrap", "gui/\(getuid())", plist])
        if bootCode == 0 { return nil }
        return "launchctl failed: \(output.isEmpty ? bootOutput : output)"
    }
}
