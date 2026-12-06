import AppKit
import Foundation

/// Is GitHub ahead of this build, and the one line installer to catch up.
/// Checked 5 seconds after launch and every 6 hours, as in Ghostty Dock.
@MainActor
final class Updates: ObservableObject {
    static let shared = Updates()

    struct Change: Identifiable, Hashable {
        let sha: String
        let title: String
        let date: Date?
        var id: String { sha }
    }

    enum State: Equatable {
        case idle, checking, upToDate, installing
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var changes: [Change] = []
    @Published private(set) var latestSha: String?
    @Published private(set) var latestDate: Date?
    @Published private(set) var lastCheck: Date?
    @Published private(set) var progress = ""

    private var timer: Timer?
    private var progressTimer: Timer?

    var available: Bool { !changes.isEmpty }

    /// "1.0.48 (b00f1b4)": the version the installer would stamp on GitHub's latest.
    var newest: String {
        guard let sha = latestSha else { return "?" }
        let count = (Int(AppInfo.version.split(separator: ".").last ?? "") ?? 0) + changes.count
        let date = latestDate.map { " · " + $0.formatted(.dateTime.day().month(.abbreviated).hour().minute()) } ?? ""
        return "1.0.\(count) (\(sha))\(date)"
    }

    var current: String {
        let date = AppInfo.built.map { " · " + $0.formatted(.dateTime.day().month(.abbreviated).hour().minute()) } ?? ""
        return "\(AppInfo.version) (\(AppInfo.commit))\(date)"
    }

    var checkedText: String {
        guard let lastCheck else { return "not checked yet" }
        if Date().timeIntervalSince(lastCheck) < 60 { return "checked just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return "checked " + formatter.localizedString(for: lastCheck, relativeTo: Date())
    }

    func startSchedule() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.check() }
        timer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
    }

    func check() {
        guard state != .checking, state != .installing else { return }
        state = .checking
        Task {
            do {
                try await fetch()
                state = .upToDate
            } catch {
                state = .failed("Could not reach GitHub: \(error.localizedDescription)")
            }
            lastCheck = Date()
        }
    }

    private func fetch() async throws {
        let base = "https://api.github.com/repos/\(Project.repo)"
        let path = AppInfo.commit == "local" ? "\(base)/commits?sha=main&per_page=10" : "\(base)/compare/\(AppInfo.commit)...main"
        var request = URLRequest(url: URL(string: path)!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("WhatsAppRelayUI", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "GitHub answered \(code)"]) }

        let json = try JSONSerialization.jsonObject(with: data)
        let commits: [[String: Any]]
        if let list = json as? [[String: Any]] {
            commits = list.reversed()  // oldest first, like compare
        } else if let compare = json as? [String: Any] {
            commits = (compare["status"] as? String) == "behind" || (compare["status"] as? String) == "identical"
                ? [] : (compare["commits"] as? [[String: Any]] ?? [])
        } else {
            commits = []
        }

        let iso = ISO8601DateFormatter()
        let parsed: [Change] = commits.map { item in
            let commit = item["commit"] as? [String: Any]
            let message = (commit?["message"] as? String ?? "").components(separatedBy: "\n").first ?? ""
            let date = ((commit?["committer"] as? [String: Any])?["date"] as? String).flatMap(iso.date(from:))
            return Change(sha: String((item["sha"] as? String ?? "").prefix(7)), title: message, date: date)
        }
        changes = Array(parsed.reversed())  // newest first
        latestSha = changes.first?.sha ?? AppInfo.commit
        latestDate = changes.first?.date
    }

    func confirmInstall() {
        let alert = NSAlert()
        alert.messageText = "Update to \(newest.components(separatedBy: " · ").first ?? "the latest version")?"
        alert.informativeText = "Runs the one line installer: pulls from GitHub, rebuilds the app and restarts the service. WhatsApp stays linked; it reconnects within a few seconds."
        alert.addButton(withTitle: "Update now")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { install() }
    }

    /// The installer replaces and relaunches this app, so its output goes to a file (a pipe
    /// to a process it is about to quit would stop it), and progress is the file's last line.
    func install() {
        state = .installing
        progress = "Starting…"
        let log = RelayConfig.dataDir.appendingPathComponent("update.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: log) else {
            state = .failed("Could not write \(log.path)")
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-lc", Project.installCommand]
        process.standardOutput = handle
        process.standardError = handle
        process.terminationHandler = { finished in
            Task { @MainActor in
                Updates.shared.progressTimer?.invalidate()
                if finished.terminationStatus == 0 {
                    Updates.shared.progress = "Updated"
                    Updates.shared.changes = []
                    Updates.shared.state = .upToDate
                } else {
                    Updates.shared.state = .failed("The installer stopped (exit \(finished.terminationStatus)). See \(log.path).")
                }
            }
        }
        do {
            try process.run()
        } catch {
            state = .failed(error.localizedDescription)
            return
        }

        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            let last = text.split(separator: "\n").last(where: { $0.hasPrefix("==>") }).map { String($0.dropFirst(4)) }
            Task { @MainActor in if let last { Updates.shared.progress = last } }
        }
    }
}
