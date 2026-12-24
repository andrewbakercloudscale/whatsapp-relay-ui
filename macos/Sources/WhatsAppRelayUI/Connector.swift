import AppKit
import Foundation
import SwiftUI

/// Server mode: can Claude on this Mac reach the relay? Its connector (mcp-ssh-proxy.mjs) goes
/// over ssh to the server, and over the server's HTTPS address with this Mac's device token
/// when ssh is blocked. This checks both routes itself, and reads how the connector's last
/// start went (connector.json), so a broken connector turns the icon red with the fix.
struct ConnectorProblem: Equatable {
    enum Kind: Equatable { case unreachable, tokenRefused, noFallback, connectorDown }
    var kind: Kind
    var message: String
    /// The steps to fix it, in order.
    var steps: [String]
    /// When the connector reported the failure (connectorDown), so Dismiss can hide just that one.
    var failedAt: Date?
}

/// How the connector's last start went, as it wrote it.
struct ConnectorStatus: Decodable {
    var state: String
    var at: String
    var detail: String?

    var date: Date? { ISO8601DateFormatter.withFractions.date(from: at) ?? ISO8601DateFormatter().date(from: at) }
}

extension ISO8601DateFormatter {
    static let withFractions: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}

enum ConnectorProbe {
    enum HttpsResult: Equatable { case ok, noFallback, refused, failed(String) }

    static var statusFile: URL { RelayConfig.dataDir.appendingPathComponent("connector.json") }
    static var fallbackFile: URL { RelayConfig.dataDir.appendingPathComponent("remote-mcp.json") }

    static func readStatus() -> ConnectorStatus? {
        guard let data = try? Data(contentsOf: statusFile) else { return nil }
        return try? JSONDecoder().decode(ConnectorStatus.self, from: data)
    }

    /// nil when ssh to the server works, else what went wrong.
    static func ssh(_ host: String) async -> String? {
        let result = await run("/usr/bin/ssh", ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", host, "true"], timeout: 15)
        if result.status == 0 { return nil }
        return result.timedOut ? "ssh to \(host) got no answer" : (result.lastLine.isEmpty ? "ssh to \(host) failed" : result.lastLine)
    }

    /// The HTTPS route the connector falls back to, tried the way it uses it.
    static func https() async -> HttpsResult {
        struct Fallback: Decodable { var url: String; var token: String }
        guard let data = try? Data(contentsOf: fallbackFile),
              let fallback = try? JSONDecoder().decode(Fallback.self, from: data),
              let url = URL(string: fallback.url) else { return .noFallback }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.httpMethod = "POST"
        request.setValue("Bearer \(fallback.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"whatsapp-relay-ui-check","version":"1"}}}"#.utf8)
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 { return .refused }
            return (200..<300).contains(code) ? .ok : .failed("\(url.host ?? "the server") answered \(code)")
        } catch {
            return .failed("\(url.host ?? "the server"): \(error.localizedDescription)")
        }
    }

    /// Get a new device token for this Mac over ssh (what the installer does), so the
    /// connector can fall back to HTTPS. nil on success, else what went wrong.
    static func repairToken(_ host: String) async -> String? {
        // The same name the installer uses, so this replaces its token rather than adding one.
        let local = await run("/usr/sbin/scutil", ["--get", "LocalHostName"], timeout: 5).output
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let name = "mac-" + (local.isEmpty ? "this-mac" : local)
            .replacingOccurrences(of: "[^A-Za-z0-9-]", with: "-", options: .regularExpression)
        let result = await run("/usr/bin/ssh", ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", host,
                                                ".local/bin/whatsapp-relay remote device-token \(name) --json"], timeout: 40)
        guard result.status == 0, result.output.contains("\"token\"") else {
            if result.timedOut { return "ssh to \(host) got no answer: pause Zscaler (or use another network) and try again" }
            return result.lastLine.isEmpty ? "the server did not give a token (is remote access on?)" : result.lastLine
        }
        do {
            try Data(result.output.utf8).write(to: fallbackFile, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fallbackFile.path)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private struct RunResult { var status: Int32; var output: String; var lastLine: String; var timedOut: Bool }

    private static func run(_ path: String, _ args: [String], timeout: TimeInterval) async -> RunResult {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = args
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            process.environment = env
            process.standardInput = FileHandle.nullDevice
            let out = Pipe(), err = Pipe()
            process.standardOutput = out
            process.standardError = err
            let state = RunState()
            let finish: @Sendable (Int32) -> Void = { status in
                guard state.claim() else { return }
                let output = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                let errors = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                let last = errors.split(separator: "\n").last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
                continuation.resume(returning: RunResult(status: status, output: output, lastLine: last, timedOut: state.timedOut))
            }
            process.terminationHandler = { finish($0.terminationStatus) }
            do { try process.run() } catch {
                finish(-1)
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if process.isRunning { state.timedOut = true; process.terminate() }
            }
        }
    }

    /// Finishes a run once, whichever of exit and timeout comes first.
    private final class RunState: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        var timedOut = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    /// Diagnose from both routes and the connector's own report.
    static func diagnose(host: String, ssh sshError: String?, https: HttpsResult, status: ConnectorStatus?, dismissedAt: Date?) -> ConnectorProblem? {
        if let sshError, https != .ok {
            switch https {
            case .refused:
                return ConnectorProblem(kind: .tokenRefused,
                    message: "Claude on this Mac can't reach WhatsApp Relay. ssh to \(host) is blocked (\(sshError)) and the server refused this Mac's HTTPS device token.",
                    steps: ["Pause Zscaler, or join a network that allows ssh.", "Click Re-pair this Mac.", "Restart the whatsapp-relay connector in Claude."])
            case .noFallback:
                return ConnectorProblem(kind: .noFallback,
                    message: "Claude on this Mac can't reach WhatsApp Relay. ssh to \(host) is blocked (\(sshError)) and there is no HTTPS fallback set up.",
                    steps: ["Pause Zscaler, or join a network that allows ssh.", "Click Set up HTTPS fallback (needs remote access on the server), so this doesn't happen again.", "Restart the whatsapp-relay connector in Claude."])
            case .failed(let why):
                return ConnectorProblem(kind: .unreachable,
                    message: "Claude on this Mac can't reach WhatsApp Relay: ssh to \(host) is blocked (\(sshError)) and HTTPS failed too (\(why)).",
                    steps: ["Check this Mac's internet connection.", "Pause Zscaler or any VPN, then click Check again.", "If \(host) is off, turn it on."])
            case .ok:
                break
            }
        }
        // Both routes work, but the connector Claude started earlier gave up; Claude doesn't retry by itself.
        guard let status, let at = status.date else { return nil }
        let stuck = status.state == "starting" && Date().timeIntervalSince(at) > 60
        guard status.state == "failed" || stuck else { return nil }
        if let dismissedAt, at <= dismissedAt { return nil }
        let when = at.formatted(date: .omitted, time: .shortened)
        let why = stuck ? "it got no answer before Claude gave up" : (status.detail ?? "it lost the connection")
        return ConnectorProblem(kind: .connectorDown,
            message: "Claude's whatsapp-relay connector failed at \(when): \(why). The relay is reachable now, but Claude won't retry on its own.",
            steps: ["Claude Desktop: Settings → Developer → whatsapp-relay → Restart (or quit and reopen Claude).",
                    "Claude Code: type /mcp, pick whatsapp-relay, then Reconnect.",
                    "Click Dismiss once it works."],
            failedAt: at)
    }
}

/// The connector notice: what is broken, the steps, and the buttons that fix it.
struct ConnectorNotice: View {
    @ObservedObject var model: RelayModel
    let problem: ConnectorProblem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(problem.message, systemImage: "bolt.horizontal.circle.fill")
                .font(.callout).foregroundStyle(Theme.red).fixedSize(horizontal: false, vertical: true)
            ForEach(Array(problem.steps.enumerated()), id: \.offset) { index, step in
                Text("\(index + 1). \(step)").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if problem.kind == .tokenRefused || problem.kind == .noFallback {
                    Button { Task { await model.repairConnector() } } label: {
                        Label(problem.kind == .tokenRefused ? "Re-pair this Mac" : "Set up HTTPS fallback", systemImage: "key.fill")
                    }
                    .buttonStyle(FilledButton(color: Theme.brand))
                    .disabled(model.connectorBusy)
                    .help("Asks the server over ssh for a new device token for this Mac, so Claude can use HTTPS when ssh is blocked.")
                }
                Button { Task { await model.checkConnector(force: true) } } label: {
                    Label("Check again", systemImage: "arrow.clockwise")
                }
                .buttonStyle(PillButton(color: Theme.blue))
                .disabled(model.connectorBusy)
                if problem.kind == .connectorDown {
                    Button { model.dismissConnectorProblem() } label: { Label("Dismiss", systemImage: "xmark") }
                        .buttonStyle(PillButton(color: Theme.slate))
                }
                if model.connectorBusy { ProgressView().controlSize(.small) }
            }
        }
    }
}
