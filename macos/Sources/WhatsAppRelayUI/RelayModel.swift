import AppKit
import SwiftUI
import Foundation
import ServiceManagement
import UserNotifications

enum Health: Int, Comparable {
    case healthy, working, unknown, broken

    init(_ word: String?) {
        switch word {
        case "healthy": self = .healthy
        case "working": self = .working
        case "broken": self = .broken
        default: self = .unknown
        }
    }

    static func < (lhs: Health, rhs: Health) -> Bool { lhs.rawValue < rhs.rawValue }
}

@MainActor
final class RelayModel: ObservableObject {
    @Published private(set) var status: HostStatus?
    @Published private(set) var serviceError: String?
    @Published private(set) var lastChecked: Date?
    /// This Mac has no working internet (dead hotspot, captive portal), so a remote relay
    /// or WhatsApp itself is out of reach without anything being wrong with the relay.
    @Published private(set) var offline = false
    private var lastProbe: Date?
    /// What a button is doing right now. Results do not stay here: a failure goes to the
    /// events list (the audit trail) and the line clears, so it never sits beside "Connected".
    @Published var actionMessage: String?
    /// Events this app saw itself (a restart that failed while the service was unreachable),
    /// shown with the service's own events.
    @Published private(set) var localEvents: [HostEvent] = []
    /// Assistant reply settings (which number, which never, signature), and the last save error.
    @Published private(set) var assistant: AssistantSettings?
    @Published private(set) var assistantError: String?
    @Published var busy = false
    /// Server mode: Claude's connector can't reach the relay (or its last start failed), with the fix.
    @Published private(set) var connectorProblem: ConnectorProblem?
    @Published private(set) var connectorBusy = false
    private var connectorCheckedAt: Date?
    private var connectorSsh: String?
    private var connectorHttps: ConnectorProbe.HttpsResult = .ok
    private var connectorNotified = false
    private var connectorDismissedAt: Date? {
        get { UserDefaults.standard.object(forKey: "connectorDismissedAt") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "connectorDismissedAt") }
    }

    /// Account someone asked a QR for; the window stays on its QR until it links.
    @Published var linkingAccountId: String?
    /// The add account wizard: the account it created (nil while naming), the name typed, and its error.
    @Published var wizardAccountId: String?
    @Published var wizardName = ""
    @Published var wizardError: String?
    @Published var wizardBusy = false

    private let client = RelayClient()
    private var timer: Timer?
    private var brokenSince: [String: Date] = [:]
    private var notified: Set<String> = []
    private var serviceBrokenSince: Date?
    private var serviceNotified = false
    private let launchedAt = Date()
    private var loginCheckDone = false
    private var autoLinkDone = false

    /// Broken this long before we notify, so a routine reconnect stays quiet.
    private let outageGrace: TimeInterval = 90
    /// Give the host time to connect after login before judging it.
    private let loginGrace: TimeInterval = 25

    var onNeedsAttention: (() -> Void)?

    var accounts: [AccountStatus] { status?.allAccounts ?? [] }
    var isMultiAccount: Bool { accounts.count > 1 }

    func account(_ id: String?) -> AccountStatus? {
        guard let id else { return nil }
        return accounts.first { $0.id == id }
    }

    /// The account whose QR the window shows: the one being linked, else any waiting for a scan.
    var linkingAccount: AccountStatus? {
        if let account = account(linkingAccountId), account.status != "connected" { return account }
        return accounts.first { $0.qr != nil && $0.id != wizardAccountId }
    }

    /// Worst of all accounts: one broken number turns the icon red.
    var health: Health {
        if offline && hasProblem { return .working }
        if serviceError != nil || connectorProblem != nil { return .broken }
        if status?.blockedBy != nil { return .broken }
        return accounts.map { Health($0.health) }.max() ?? .unknown
    }

    /// Something looks broken: the service unreachable, or an account down.
    var hasProblem: Bool {
        serviceError != nil || connectorProblem != nil || accounts.contains { Health($0.health) == .broken }
    }

    var headline: String {
        if offline && hasProblem { return "This Mac is offline" }
        if serviceError != nil { return "Relay service not running" }
        if connectorProblem != nil { return "Claude can't reach the relay" }
        if status?.blockedBy != nil { return "Blocked by another relay process" }
        guard status != nil else { return "Checking…" }
        if accounts.count == 1, let only = accounts.first { return Self.headline(only) }
        let down = accounts.filter { $0.status != "connected" }
        if down.isEmpty { return "All \(accounts.count) accounts connected" }
        return down.map { "\($0.label): \(Self.shortStatus($0).lowercased())" }.joined(separator: ", ")
    }

    var shortStatus: String {
        if offline && hasProblem { return "Mac offline" }
        if serviceError != nil { return "Service down" }
        if connectorProblem != nil { return "Connector down" }
        if status?.blockedBy != nil { return "Blocked" }
        guard status != nil else { return "Checking" }
        if accounts.count == 1, let only = accounts.first { return Self.shortStatus(only) }
        let connected = accounts.filter { $0.status == "connected" }.count
        return connected == accounts.count ? "All connected" : "\(connected) of \(accounts.count) up"
    }

    static func headline(_ account: AccountStatus) -> String {
        switch account.status {
        case "connected": return "Connected"
        case "connecting": return "Connecting…"
        case "awaiting_qr_scan": return "Waiting for QR scan"
        case "not_linked": return "Not linked: scan a QR code"
        case "stopped": return "Stopped"
        case "blocked": return "Blocked by another relay process"
        case "disconnected": return "Disconnected (\(describeDisconnect(account.lastDisconnect?.label ?? "unknown")))"
        default: return account.status
        }
    }

    static func shortStatus(_ account: AccountStatus) -> String {
        switch account.status {
        case "connected": return "Connected"
        case "connecting": return "Connecting"
        case "awaiting_qr_scan": return "Scan QR"
        case "not_linked": return "Not linked"
        case "blocked": return "Blocked"
        default: return "Disconnected"
        }
    }

    static func needsLink(_ account: AccountStatus) -> Bool {
        !account.hasCreds || account.status == "not_linked" || account.status == "awaiting_qr_scan"
    }

    /// Disconnects of this account in the events the host still remembers.
    func drops(_ account: AccountStatus) -> Int {
        (status?.events ?? []).filter { $0.kind == "status:disconnected" && ($0.account ?? "main") == account.id }.count
    }

    func label(forAccountId id: String?) -> String? {
        guard let id else { return nil }
        return account(id)?.label ?? id
    }

    static func describeDisconnect(_ label: String) -> String {
        switch label {
        case "code_500": return "bad session (500)"
        case "connection_closed": return "connection closed"
        case "connection_lost": return "connection lost"
        case "connection_replaced": return "replaced by another client"
        case "restart_required": return "restart required"
        case "timed_out": return "timed out"
        case "logged_out": return "logged out from the phone"
        default: return label.replacingOccurrences(of: "_", with: " ")
        }
    }

    static func describeEvent(_ event: HostEvent) -> (text: String, symbol: String, color: Color) {
        let detail = event.detail ?? ""
        let drop = detail.hasPrefix("last_disconnect=")
            ? describeDisconnect(String(detail.dropFirst("last_disconnect=".count))) : detail
        switch event.kind {
        case "status:connected": return ("Connected", "checkmark.circle.fill", Theme.green)
        case "status:connecting": return ("Reconnecting" + (drop.isEmpty ? "" : " after \(drop)"), "arrow.triangle.2.circlepath", Theme.amber)
        case "status:disconnected": return ("Dropped" + (drop.isEmpty ? "" : ": \(drop)"), "bolt.slash.fill", Theme.red)
        case "status:awaiting_qr_scan": return ("Waiting for QR scan", "qrcode", Theme.blue)
        case "status:not_linked": return ("Not linked", "link", Theme.red)
        case "status:stopped": return ("Stopped", "stop.circle.fill", Theme.slate)
        case "host_started": return ("Service started", "play.circle.fill", Theme.blue)
        case "host_stopping": return ("Service stopping", "stop.circle.fill", Theme.slate)
        case "reconnect_requested": return ("Reconnect requested", "hand.tap.fill", Theme.blue)
        case "disconnect_requested", "unlinked": return ("Unlinked", "link", Theme.red)
        case "linked": return ("Linked", "link.circle.fill", Theme.green)
        case "link_started": return ("Linking started", "qrcode", Theme.blue)
        case "link_expired": return ("QR expired", "clock.badge.xmark", Theme.amber)
        case "logged_out_by_phone": return ("Removed from the phone", "iphone.slash", Theme.red)
        case "reclaiming": return ("Taking the session back", "arrow.uturn.backward.circle.fill", Theme.amber)
        case "action_failed": return (detail, "xmark.octagon.fill", Theme.red)
        case "connector_repaired": return (detail, "key.fill", Theme.green)
        case "send_refused": return ("Send refused: \(detail)", "hand.raised.fill", Theme.red)
        case "assistant_settings": return ("Assistant reply settings changed", "sparkles", Theme.purple)
        case "blocked": return ("Blocked: \(detail)", "lock.fill", Theme.red)
        case "takeover": return ("Unblocked: \(detail)", "lock.open.fill", Theme.green)
        case "sent": return ("Sent a message for Codex/Claude", "paperplane.fill", Theme.teal)
        case "edited": return ("Edited a message for Codex/Claude", "pencil", Theme.teal)
        case "deleted": return ("Deleted a message for Codex/Claude", "trash", Theme.slate)
        case "account_added": return ("Account added", "plus.circle.fill", Theme.blue)
        case "account_removed": return ("Account removed: \(detail.split(separator: ";").first.map(String.init) ?? "")", "minus.circle.fill", Theme.slate)
        case "account_renamed": return ("Renamed to \(detail)", "pencil.circle.fill", Theme.blue)
        case "duplicate_account": return ("Already linked: \(detail)", "exclamationmark.triangle.fill", Theme.amber)
        default: return (event.kind.replacingOccurrences(of: "_", with: " ") + (detail.isEmpty ? "" : ": \(detail)"), "circle.fill", Theme.slate)
        }
    }

    func start() {
        if let scene = DemoData.scene {
            status = DemoData.status(for: scene)
            assistant = DemoData.assistant
            if scene == "qr" { linkingAccountId = "shop" }
            if scene == "setup" { linkingAccountId = "main" }
            if scene == "add" { wizardName = "Work" }
            if scene == "qr" || scene == "added" { wizardAccountId = "shop" }
            if scene == "connector" {
                connectorProblem = ConnectorProbe.diagnose(host: "pi", ssh: "Connection closed by UNKNOWN port 65535", https: .noFallback, status: nil, dismissedAt: nil)
            }
            return
        }
        requestNotificationPermission()
        Task { await refresh() }
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
    }

    func refresh() async {
        do {
            let latest = try await client.status()
            status = latest
            serviceError = nil
            if let id = linkingAccountId, account(id)?.status == "connected" || account(id) == nil {
                linkingAccountId = nil
            }
        } catch {
            serviceError = error.localizedDescription
        }
        lastChecked = Date()
        await checkConnector()
        await checkNetwork()
        evaluateAlerts()
    }

    /// Server mode only: both of the connector's routes every 5 minutes (every 30 s while one
    /// is broken), and its own report of its last start on every refresh.
    func checkConnector(force: Bool = false) async {
        guard let host = RelayConfig.remote else { connectorProblem = nil; return }
        let interval: TimeInterval = connectorProblem == nil ? 300 : 30
        let due = force || connectorCheckedAt.map { Date().timeIntervalSince($0) > interval } ?? true
        if due {
            connectorCheckedAt = Date()
            if force { connectorBusy = true }
            async let sshError = ConnectorProbe.ssh(host)
            async let https = ConnectorProbe.https()
            (connectorSsh, connectorHttps) = await (sshError, https)
            connectorBusy = false
        }
        // The connector's own report is read every time: a restarted connector clears it at once.
        connectorProblem = ConnectorProbe.diagnose(host: host, ssh: connectorSsh, https: connectorHttps,
                                                   status: ConnectorProbe.readStatus(), dismissedAt: connectorDismissedAt)
    }

    /// Get this Mac a fresh device token over ssh, so the connector can fall back to HTTPS.
    func repairConnector() async {
        guard let host = RelayConfig.remote else { return }
        connectorBusy = true
        let error = await ConnectorProbe.repairToken(host)
        connectorBusy = false
        if let error {
            logLocal("action_failed", "HTTPS fallback for Claude: \(error)")
        } else {
            logLocal("connector_repaired", "HTTPS fallback for Claude is set up; restart the whatsapp-relay connector in Claude")
        }
        await checkConnector(force: true)
    }

    func dismissConnectorProblem() {
        connectorDismissedAt = connectorProblem?.failedAt ?? Date()
        connectorProblem = nil
    }

    /// Only while something looks broken, at most every 10 s: is it this Mac's network?
    private func checkNetwork() async {
        guard hasProblem else { offline = false; return }
        if let last = lastProbe, Date().timeIntervalSince(last) < 10 { return }
        lastProbe = Date()
        let online = await NetworkProbe.online()
        if offline && online, RelayConfig.remote != nil {
            // Back online: reconnect the tunnel now rather than at its next retry.
            AppTunnel.shared.restart()
        }
        offline = !online
    }

    private func evaluateAlerts() {
        let now = Date()

        // Never linked (a new install, or after Disconnect): open the window and ask for a
        // QR code straight away, rather than waiting for the login check.
        if !autoLinkDone, serviceError == nil, let main = accounts.first(where: { $0.main }),
           !main.hasCreds, main.status == "not_linked" {
            autoLinkDone = true
            loginCheckDone = true
            onNeedsAttention?()
            Task { await connect(main.id) }
            return
        }

        // "Popup when I log in": one check, once the host has had time to connect.
        if !loginCheckDone && now.timeIntervalSince(launchedAt) > loginGrace {
            loginCheckDone = true
            if health == .broken || health == .unknown {
                notify(title: "WhatsApp Relay needs attention", body: headline)
                serviceNotified = serviceError != nil
                for account in accounts where Health(account.health) == .broken { notified.insert(account.id) }
                onNeedsAttention?()
            }
        }

        // No internet here: nothing is wrong with the relay, so hold every alert until it is back.
        if offline {
            serviceBrokenSince = nil
            brokenSince.removeAll()
            return
        }

        // Claude's connector (server mode): tell once per outage, with the fix in the window.
        if let problem = connectorProblem {
            if !connectorNotified {
                connectorNotified = true
                notify(title: "Claude can't reach WhatsApp Relay", body: problem.steps.first ?? problem.message)
                onNeedsAttention?()
            }
        } else {
            connectorNotified = false
        }

        // The service itself.
        if serviceError != nil {
            if serviceBrokenSince == nil { serviceBrokenSince = now }
            if !serviceNotified, let since = serviceBrokenSince, now.timeIntervalSince(since) > outageGrace {
                serviceNotified = true
                notify(title: "WhatsApp Relay is down", body: headline)
                onNeedsAttention?()
            }
            return
        }
        if serviceNotified { notify(title: "WhatsApp Relay service is back", body: shortStatus) }
        serviceBrokenSince = nil
        serviceNotified = false

        // Each account on its own, so one number dropping is reported by name.
        for account in accounts where account.id != wizardAccountId {
            let name = isMultiAccount ? "WhatsApp (\(account.label))" : "WhatsApp Relay"
            switch Health(account.health) {
            case .broken:
                if brokenSince[account.id] == nil { brokenSince[account.id] = now }
                if !notified.contains(account.id), let since = brokenSince[account.id], now.timeIntervalSince(since) > outageGrace {
                    notified.insert(account.id)
                    notify(title: "\(name) is down", body: Self.headline(account))
                    onNeedsAttention?()
                }
            case .healthy:
                if notified.contains(account.id) {
                    notify(title: "\(name) is back", body: account.user.map { "Connected as \(Self.prettyUser($0))" } ?? "Connected")
                }
                brokenSince[account.id] = nil
                notified.remove(account.id)
            default:
                break
            }
        }
    }

    // MARK: Actions

    func connect(_ id: String) async {
        linkingAccountId = id
        await perform("Requesting QR code…") { try await self.client.connect(id) }
    }

    /// Blocked: stop the other relay process holding WhatsApp (or clear its leftover lock).
    func takeOver() async {
        await perform("Stopping the other relay process…") {
            do {
                return try await self.client.takeOver()
            } catch {
                if error.localizedDescription.contains("not_found") {
                    throw NSError(domain: "relay", code: 404, userInfo: [NSLocalizedDescriptionKey:
                        "the service is too old to do this. Update it: About → Update now"])
                }
                throw error
            }
        }
    }

    func reconnect(_ id: String) async {
        await perform("Reconnecting…") { try await self.client.reconnect(id) }
    }

    func disconnect(_ id: String) async {
        if linkingAccountId == id { linkingAccountId = nil }
        await perform("Unlinking…") { try await self.client.disconnect(id) }
    }

    // MARK: Add account wizard

    enum WizardStep: Int { case name, scan, done }

    var wizardAccount: AccountStatus? { account(wizardAccountId) }

    var wizardStep: WizardStep {
        guard let account = wizardAccount else { return .name }
        return account.status == "connected" ? .done : .scan
    }

    /// Set when the phone scanned is already linked here: the host unlinks the copy.
    var wizardDuplicate: String? {
        guard let id = wizardAccountId, wizardAccount?.hasCreds == false else { return nil }
        return status?.events.last(where: { $0.account == id && $0.kind == "duplicate_account" })?.detail
    }

    /// The linking window closed before anyone scanned.
    var wizardExpired: Bool {
        guard let account = wizardAccount else { return false }
        return account.qr == nil && account.qrExpiresAt == nil && account.status == "not_linked"
    }

    func wizardCreate() async {
        let name = wizardName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { wizardError = "Give the account a name."; return }
        if accounts.contains(where: { $0.label.caseInsensitiveCompare(name) == .orderedSame }) {
            wizardError = "You already have an account called \(name)."
            return
        }
        wizardBusy = true
        wizardError = nil
        let before = Set(accounts.map(\.id))
        do {
            status = try await client.addAccount(label: name)
            wizardAccountId = accounts.first { !before.contains($0.id) }?.id
        } catch {
            wizardError = error.localizedDescription
        }
        wizardBusy = false
    }

    func wizardNewCode() async {
        guard let id = wizardAccountId else { return }
        wizardBusy = true
        wizardError = nil
        do { status = try await client.connect(id) } catch { wizardError = error.localizedDescription }
        wizardBusy = false
    }

    /// Back out: an account that never linked is removed again, so no empty card is left behind.
    func wizardCancel() async {
        if let id = wizardAccountId, wizardStep != .done {
            _ = try? await client.removeAccount(id)
            await refresh()
        }
        resetWizard()
    }

    func resetWizard() {
        wizardAccountId = nil
        wizardName = ""
        wizardError = nil
        wizardBusy = false
    }

    func renameAccount(_ id: String, to label: String) async {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        await perform("Renaming…") { try await self.client.renameAccount(id, label: name) }
    }

    func removeAccount(_ id: String) async {
        if linkingAccountId == id { linkingAccountId = nil }
        brokenSince[id] = nil
        notified.remove(id)
        await perform("Removing…") { try await self.client.removeAccount(id) }
    }

    func loadAssistant() async {
        if DemoData.scene != nil { return }
        do {
            assistant = try await client.assistant()
            assistantError = nil
        } catch {
            assistantError = "Could not load the assistant settings: \(error.localizedDescription)"
        }
    }

    func saveAssistant(_ change: [String: Any]) async {
        if DemoData.scene != nil { return }
        do {
            assistant = try await client.saveAssistant(change)
            assistantError = nil
        } catch {
            assistantError = error.localizedDescription
            await loadAssistant()
        }
    }

    /// One line for the menu: where assistant replies come from.
    var assistantSummary: String? {
        guard let settings = assistant else { return nil }
        let from = settings.replyFrom == AssistantSettings.sameNumber
            ? "from the number they wrote to" : "always from \(account(settings.replyFrom)?.label ?? settings.replyFrom)"
        let off = accounts.filter { !settings.rules($0.id).allowSend }.map(\.label)
        let signed = accounts.contains { !settings.rules($0.id).signature.isEmpty }
        return (["Replies \(from)"] + (off.isEmpty ? [] : ["never \(off.joined(separator: ", "))"])
                + (signed ? ["signed"] : [])).joined(separator: " · ")
    }

    /// Service events and this app's own, oldest first.
    var allEvents: [HostEvent] {
        ((status?.events ?? []) + localEvents).sorted { $0.at < $1.at }
    }

    /// A button's outcome: failures into the events list, and the line clears.
    private func finish(failure: String?) {
        if let failure { logLocal("action_failed", failure) }
        actionMessage = nil
    }

    private func logLocal(_ kind: String, _ detail: String) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let text = detail.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        localEvents.append(HostEvent(at: formatter.string(from: Date()), kind: kind, detail: text, account: nil))
        localEvents = Array(localEvents.suffix(20))
    }

    func restartService() async {
        busy = true
        actionMessage = "Restarting service…"
        let error = await Task.detached { ServiceControl.restart() }.value
        try? await Task.sleep(for: .seconds(2))
        await refresh()
        finish(failure: error)
        busy = false
    }

    private func perform(_ message: String, _ action: @escaping () async throws -> HostStatus) async {
        busy = true
        actionMessage = message
        var failure: String?
        do {
            status = try await action()
            serviceError = nil
        } catch {
            failure = "\(message.replacingOccurrences(of: "…", with: "")) failed: \(error.localizedDescription)"
        }
        finish(failure: failure)
        busy = false
    }

    func openLog() {
        guard RelayConfig.remote != nil else {
            NSWorkspace.shared.open(RelayConfig.logFile)
            return
        }
        // The log lives on the server: fetch its tail and open that.
        actionMessage = "Fetching the log from \(RelayConfig.whereLabel)…"
        Task {
            let (code, output) = await Task.detached { ServiceControl.remote("log 500") }.value
            let file = RelayConfig.dataDir.appendingPathComponent("relay-host.server.log")
            if code == 0, (try? output.write(to: file, atomically: true, encoding: .utf8)) != nil {
                actionMessage = nil
                NSWorkspace.shared.open(file)
            } else {
                finish(failure: "Fetching the log failed: \(output)")
            }
        }
    }

    // MARK: Launch at login

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                logLocal("action_failed", "Launch at login failed: \(error.localizedDescription)")
            }
            objectWillChange.send()
        }
    }

    // MARK: Notifications

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    static func prettyUser(_ jid: String) -> String {
        // "27821234567:12@s.whatsapp.net" -> "+27821234567"
        let number = jid.split(separator: "@").first.map(String.init) ?? jid
        return "+" + (number.split(separator: ":").first.map(String.init) ?? number)
    }

    static func date(_ iso: String?) -> Date? {
        guard let iso else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = parser.date(from: iso) { return date }
        parser.formatOptions = [.withInternetDateTime]
        return parser.date(from: iso)
    }

    /// "Today 19:42", "Yesterday 08:15", "27 Nov 20:01".
    static func clockTime(_ iso: String?) -> String? {
        guard let date = date(iso) else { return nil }
        let time = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(date) { return "Today \(time)" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday \(time)" }
        return date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }

    static func relativeTime(_ iso: String?) -> String? {
        guard let date = date(iso) else { return nil }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}


/// Whether this Mac can reach the internet at all. Two unrelated hosts over HTTPS, so a
/// captive portal (which cannot answer TLS for them) counts as offline too.
enum NetworkProbe {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 6
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    static func online() async -> Bool {
        // Any HTTPS answer at all proves traffic flows; the status code does not matter.
        for url in ["https://www.apple.com/library/test/success.html", "https://www.cloudflare.com/cdn-cgi/trace"] {
            var request = URLRequest(url: URL(string: url)!)
            request.httpMethod = "HEAD"
            if let (_, response) = try? await session.data(for: request), response is HTTPURLResponse {
                return true
            }
        }
        return false
    }
}
