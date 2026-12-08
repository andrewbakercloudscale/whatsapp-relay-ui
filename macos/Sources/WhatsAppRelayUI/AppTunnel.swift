import AppKit
import Foundation
import Network

/// Server mode: the app runs the ssh tunnel to the server itself, as its own child process.
///
/// The launchd tunnel agent is a background job, and on recent macOS a background ssh can't keep
/// the Local Network permission: a ProxyCommand that tries the home LAN first then hangs until
/// someone clicks Allow, every time. The app is a real bundle that keeps the permission once
/// granted, and its children inherit it. While the app runs, the launchd agent is stopped; it
/// is started again when the app quits, so the tunnel never has no owner.
@MainActor
final class AppTunnel: ObservableObject {
    static let shared = AppTunnel()

    /// The last thing ssh said, for the notice under "Can't reach the relay".
    @Published private(set) var lastError: String?
    @Published private(set) var running = false

    private var process: Process?
    private var startedAt: Date?
    private var retryDelay: TimeInterval = 2
    private var retryTask: Task<Void, Never>?
    private var stopping = false
    private var browser: NWBrowser?

    private var agentTarget: String { "gui/\(getuid())/\(RelayConfig.tunnelLabel)" }
    private var agentPlist: String { NSHomeDirectory() + "/Library/LaunchAgents/\(RelayConfig.tunnelLabel).plist" }
    private var logFile: URL { RelayConfig.dataDir.appendingPathComponent("tunnel.log") }

    var enabled: Bool { RelayConfig.remote != nil && DemoData.scene == nil }

    /// ssh connected to something that never answered: the LAN route blocked by macOS.
    var suspectsLocalNetwork: Bool {
        guard let lastError else { return false }
        return lastError.contains("banner exchange") || lastError.contains("Operation timed out")
            || lastError.contains("No route to host")
    }

    func start() {
        guard enabled, process == nil else { return }
        stopping = false
        // Hand the port over from the launchd agent (it is restored when the app quits).
        ServiceControl.run(["bootout", agentTarget])
        launch()
    }

    /// Reconnect now (Start service, back online), instead of at the next retry.
    func restart() {
        guard enabled else { return }
        retryTask?.cancel()
        retryDelay = 2
        if let process, process.isRunning {
            process.terminate()  // the termination handler launches a new one
        } else {
            process = nil
            launch()
        }
    }

    /// App quitting: stop ours and give the tunnel back to launchd.
    func stop() {
        guard enabled else { return }
        stopping = true
        retryTask?.cancel()
        // Not waitUntilExit: with a terminationHandler set it can block the quitting app forever.
        if let process {
            process.terminate()
            for _ in 0..<20 where process.isRunning { usleep(100_000) }
        }
        process = nil
        if FileManager.default.fileExists(atPath: agentPlist) {
            ServiceControl.run(["bootstrap", "gui/\(getuid())", agentPlist])
        }
    }

    /// Ask macOS for Local Network access (browsing for ssh servers shows the prompt), then
    /// open its settings page in case it was turned down earlier, and reconnect.
    func requestLocalNetwork() {
        let browser = NWBrowser(for: .bonjour(type: "_ssh._tcp", domain: nil), using: .tcp)
        browser.stateUpdateHandler = { _ in }
        browser.browseResultsChangedHandler = { _, _ in }
        browser.start(queue: .main)
        self.browser = browser
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(15))
            self.browser?.cancel()
            self.browser = nil
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
            NSWorkspace.shared.open(url)
        }
        restart()
    }

    private func launch() {
        guard let host = RelayConfig.remote, !stopping else { return }
        let port = RelayConfig.port
        let ssh = Process()
        ssh.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        ssh.arguments = ["-N", "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes",
                         "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3", "-o", "ConnectTimeout=30",
                         "-L", "127.0.0.1:\(port):127.0.0.1:\(port)", host]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        ssh.environment = env
        ssh.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        ssh.standardOutput = pipe
        ssh.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in AppTunnel.shared.output(text) }
        }
        ssh.terminationHandler = { finished in
            pipe.fileHandleForReading.readabilityHandler = nil
            let code = finished.terminationStatus
            Task { @MainActor in AppTunnel.shared.exited(finished, code: code) }
        }
        do {
            try ssh.run()
            process = ssh
            startedAt = Date()
            running = true
            log("started ssh tunnel to \(host) (pid \(ssh.processIdentifier))")
        } catch {
            lastError = error.localizedDescription
            log("could not start ssh: \(error.localizedDescription)")
            scheduleRetry()
        }
    }

    private func exited(_ finished: Process, code: Int32) {
        guard finished === process else { return }
        process = nil
        running = false
        log("ssh tunnel exited (\(code))")
        if stopping { return }
        // A tunnel that held for a minute was fine: start again quickly.
        if let startedAt, Date().timeIntervalSince(startedAt) > 60 { retryDelay = 2 }
        scheduleRetry()
    }

    private func scheduleRetry() {
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 30)
        retryTask?.cancel()
        retryTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, process == nil else { return }
            launch()
        }
    }

    private func output(_ text: String) {
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            lastError = trimmed
            log(trimmed)
        }
    }

    /// Timestamped, and capped: the old launchd log grew without end.
    private func log(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let data = Data("\(stamp) \(line)\n".utf8)
        let manager = FileManager.default
        if let size = (try? manager.attributesOfItem(atPath: logFile.path))?[.size] as? Int, size > 512_000 {
            let old = logFile.appendingPathExtension("1")
            try? manager.removeItem(at: old)
            try? manager.moveItem(at: logFile, to: old)
        }
        if let handle = try? FileHandle(forWritingTo: logFile) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: logFile)
        }
    }
}
