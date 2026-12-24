import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

enum AppInfo {
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev" }
    static var commit: String { Bundle.main.object(forInfoDictionaryKey: "WARelayCommit") as? String ?? "local" }
    static var source: String? { Bundle.main.object(forInfoDictionaryKey: "WARelaySource") as? String }
    static var built: Date? {
        (Bundle.main.object(forInfoDictionaryKey: "WARelayBuilt") as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
    }
}

/// The QR WhatsApp hands out, rendered natively so it scans cleanly.
struct QRCodeView: View {
    let payload: String

    var body: some View {
        if let image = Self.render(payload) {
            Image(nsImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .padding(12)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 10))
        } else {
            Text("Could not render QR code").foregroundStyle(Theme.red)
        }
    }

    static func render(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

// MARK: Header

struct HeaderView: View {
    @ObservedObject var model: RelayModel
    @ObservedObject private var updates = Updates.shared

    var body: some View {
        HStack(spacing: 12) {
            SymbolTile(symbol: "message.fill", color: Theme.brand, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text("WhatsApp Relay UI").font(.title3.weight(.bold))
                Text(subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if updates.available {
                Button { AboutWindow.show() } label: { Label("Update", systemImage: "arrow.down.circle.fill") }
                    .buttonStyle(FilledButton(color: Theme.blue))
                    .help("Version \(updates.newest) is on GitHub. Click for About and Update")
            }
            Pill(text: model.shortStatus, color: model.health.color, large: true)
        }
    }

    private var subtitle: String {
        var parts = ["v\(AppInfo.version)"]
        if let remote = RelayConfig.remote { parts.append("on \(remote)") }
        if model.isMultiAccount {
            parts.append("\(model.accounts.count) accounts")
        } else if let only = model.accounts.first, let user = only.user {
            parts.append(only.userName.map { "\($0) · \(RelayModel.prettyUser(user))" } ?? RelayModel.prettyUser(user))
        }
        return parts.joined(separator: "  ·  ")
    }
}

/// Service-wide problems and the result of the last button press.
struct NoticeView: View {
    @ObservedObject var model: RelayModel
    @ObservedObject private var tunnel = AppTunnel.shared

    var body: some View {
        if model.serviceError != nil || (model.offline && model.hasProblem) || model.status?.blockedBy != nil || model.actionMessage != nil
            || model.connectorProblem != nil {
            VStack(alignment: .leading, spacing: 8) {
                if model.offline && model.hasProblem {
                    Label("This Mac has no internet (the Wi-Fi or hotspot is not passing traffic). "
                          + (RelayConfig.remote.map { "The relay on \($0) is most likely fine; " } ?? "")
                          + "this clears by itself when the network is back.",
                          systemImage: "wifi.slash")
                        .font(.callout).foregroundStyle(Theme.amber).fixedSize(horizontal: false, vertical: true)
                } else if let error = model.serviceError {
                    Label(error, systemImage: "exclamationmark.octagon.fill")
                        .font(.callout).foregroundStyle(Theme.red).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button { Task { await model.restartService() } } label: { Label("Start service", systemImage: "play.fill") }
                            .buttonStyle(FilledButton(color: Theme.brand))
                        if tunnel.suspectsLocalNetwork {
                            Button { tunnel.requestLocalNetwork() } label: { Label("Grant permission", systemImage: "network") }
                                .buttonStyle(FilledButton(color: Theme.blue))
                                .help("Lets this app reach \(RelayConfig.remote ?? "the server") on your home network. Click Allow when macOS asks, or turn on WhatsApp Relay UI under Local Network in the settings page that opens.")
                        }
                    }
                    if tunnel.suspectsLocalNetwork {
                        Text("The tunnel reached the network but got no answer. macOS is probably blocking this app from your local network.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let problem = model.connectorProblem, !model.offline {
                    ConnectorNotice(model: model, problem: problem)
                }
                if let blocked = model.status?.blockedBy {
                    Label("The WhatsApp session is held by \(blocked), so this relay can't connect.", systemImage: "lock.fill")
                        .font(.callout).foregroundStyle(Theme.red).fixedSize(horizontal: false, vertical: true)
                    Button { Task { await model.takeOver() } } label: {
                        Label("Stop it and connect", systemImage: "bolt.horizontal.circle.fill")
                    }
                    .buttonStyle(FilledButton(color: Theme.red))
                    .disabled(model.busy)
                    .help("Stops the other relay process (or clears the lock it left behind after a crash or reboot), then connects WhatsApp here.")
                }
                if let message = model.actionMessage {
                    HStack(spacing: 6) {
                        if model.busy { ProgressView().controlSize(.small) }
                        Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.slate.opacity(0.1)))
        }
    }
}

// MARK: Account card

/// One WhatsApp account: its connection, the last message in, and its buttons.
struct AccountCard: View {
    @ObservedObject var model: RelayModel
    let account: AccountStatus
    var compact = false
    var showQR: () -> Void
    @State private var confirmDisconnect = false
    @State private var confirmRemove = false
    @State private var renaming = false
    @State private var newName = ""

    private var health: Health { Health(account.health) }

    var body: some View {
        Card(title: title, symbol: account.main ? "person.crop.circle.fill" : "person.crop.circle.badge.plus",
             tint: health.color, trailing: AnyView(HStack(spacing: 6) {
                Button { startRename() } label: { Image(systemName: "pencil") }
                    .buttonStyle(PillButton(color: Theme.blue))
                    .help("Rename this account (the name Codex and Claude use for it)")
                Pill(text: RelayModel.shortStatus(account), color: health.color)
             })) {
            if renaming {
                HStack(spacing: 6) {
                    TextField("Account name, e.g. Personal", text: $newName).textFieldStyle(.roundedBorder)
                        .onSubmit(saveName)
                        .onExitCommand { renaming = false }
                    Button { saveName() } label: { Label("Save", systemImage: "checkmark") }.buttonStyle(FilledButton(color: Theme.green))
                    Button { renaming = false } label: { Label("Cancel", systemImage: "xmark") }.buttonStyle(PillButton(color: Theme.red))
                }
            }

            // Which WhatsApp this card is: the number (and profile name) it is linked as.
            if let user = account.user {
                HStack(spacing: 6) {
                    Image(systemName: "phone.fill").font(.caption).foregroundStyle(Theme.brand)
                    Text(RelayModel.prettyUser(user)).font(.callout.weight(.semibold).monospacedDigit())
                    if let name = account.userName {
                        Text("· \(name)").font(.callout).foregroundStyle(.secondary)
                    }
                    if account.main && model.isMultiAccount {
                        Pill(text: "Default", color: Theme.slate)
                    }
                }
                .lineLimit(1)
                .textSelection(.enabled)
            }
            if account.status != "connected" {
                Text(RelayModel.headline(account)).font(.body.weight(.semibold)).foregroundStyle(health.color)
            }

            FlowLayout(spacing: 6) {
                RelayKindButton()
                if let since = RelayModel.relativeTime(account.connectedAt), account.status == "connected" {
                    Pill(text: "Up \(since.replacingOccurrences(of: " ago", with: ""))", symbol: "clock", color: Theme.green)
                }
                if let chats = account.recentChatCount, account.hasCreds {
                    Pill(text: "\(chats) chats", symbol: "bubble.left.and.bubble.right", color: Theme.blue)
                }
                let drops = model.drops(account)
                if drops > 0 {
                    Pill(text: "\(drops) drop\(drops == 1 ? "" : "s") recently", symbol: "arrow.triangle.2.circlepath", color: Theme.amber)
                }
            }

            if let drop = account.lastDisconnect, let label = drop.label, account.status != "connected", account.hasCreds {
                Text("Last drop: \(RelayModel.describeDisconnect(label)) \(RelayModel.relativeTime(drop.at) ?? "")")
                    .font(.callout).foregroundStyle(.secondary)
            }

            if account.hasCreds {
                LastMessageView(message: account.lastMessage, compact: compact)
            }

            HStack(spacing: 8) {
                primaryButton
                if account.hasCreds {
                    Button { confirmDisconnect = true } label: { Label("Disconnect", systemImage: "xmark.circle") }
                        .buttonStyle(PillButton(color: Theme.red))
                        .help("Unlink this Mac from this WhatsApp account")
                }
                Spacer()
                Menu {
                    Button("Rename…") { startRename() }
                    if !account.main {
                        Divider()
                        Button("Remove account…", role: .destructive) { confirmRemove = true }
                    }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("More for this account")
            }
            .disabled(model.busy)
        }
        .confirmationDialog("Unlink \(account.label) from WhatsApp?", isPresented: $confirmDisconnect) {
            Button("Unlink", role: .destructive) { Task { await model.disconnect(account.id) } }
        } message: {
            Text("Codex and Claude lose access to this number until you scan a new QR code. The old session files are kept aside, not deleted.")
        }
        .confirmationDialog("Remove the \(account.label) account?", isPresented: $confirmRemove) {
            Button("Remove", role: .destructive) { Task { await model.removeAccount(account.id) } }
        } message: {
            Text("Unlinks it from WhatsApp and moves its files to accounts.removed in the data folder.")
        }
    }

    private var title: String {
        "WhatsApp: \(account.label)"
    }

    private func startRename() {
        newName = account.label
        renaming = true
    }

    private func saveName() {
        renaming = false
        Task { await model.renameAccount(account.id, to: newName) }
    }

    @ViewBuilder private var primaryButton: some View {
        if account.qr != nil {
            // The QR is already on screen (window) or one click away (menu).
            Button { model.linkingAccountId = account.id; showQR() } label: { Label("Show QR code", systemImage: "qrcode") }
                .buttonStyle(FilledButton(color: Theme.brand))
        } else if RelayModel.needsLink(account) {
            Button {
                model.linkingAccountId = account.id
                showQR()
                Task { await model.connect(account.id) }
            } label: { Label("Connect with QR", systemImage: "qrcode") }
                .buttonStyle(FilledButton(color: Theme.brand))
        } else {
            Button { Task { await model.reconnect(account.id) } } label: { Label("Reconnect", systemImage: "bolt.horizontal.fill") }
                .buttonStyle(FilledButton(color: Theme.blue))
                .help("Drop this WhatsApp connection and open a fresh one")
        }
    }
}

/// Last incoming message: proof that traffic is actually flowing.
struct LastMessageView: View {
    let message: LastMessage?
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: "bubble.left.fill").font(.caption).foregroundStyle(Theme.teal)
                Text("Last message in").font(.caption.weight(.semibold)).foregroundStyle(Theme.teal)
                Spacer()
                if let message, let clock = RelayModel.clockTime(message.at) {
                    Text(clock).font(.caption.weight(.semibold)).foregroundStyle(Theme.teal)
                }
            }
            if let message {
                HStack(alignment: .firstTextBaseline) {
                    Text(message.from).font(.callout.weight(.semibold)).lineLimit(1)
                    if message.isGroup {
                        Text("in \(message.chatName)").font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    if let ago = RelayModel.relativeTime(message.at) {
                        Text(ago).font(.caption).foregroundStyle(.secondary).fixedSize()
                    }
                }
                Text(message.preview)
                    .font(.callout)
                    .lineLimit(compact ? 2 : 3)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if !message.live && !compact {
                    Label("From the cache: nothing new since the service started.", systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("No incoming messages yet").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(9)
        .background(RoundedRectangle(cornerRadius: 9).fill(Theme.teal.opacity(0.08)))
    }
}

// MARK: Linking

struct LinkCard: View {
    @ObservedObject var model: RelayModel
    let account: AccountStatus

    var body: some View {
        Card(title: account.main && !model.isMultiAccount ? "Link this Mac" : "Link \(account.label)",
             symbol: "qrcode.viewfinder", tint: Theme.brand) {
            if let qr = account.qr {
                VStack(spacing: 8) {
                    QRCodeView(payload: qr).frame(width: 260, height: 260)
                    Text("WhatsApp → Settings → Linked Devices → Link a Device").font(.callout.weight(.semibold))
                    if !account.main {
                        Text("Scan it from the phone with the number you want to add as \(account.label).")
                            .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    if let expires = RelayModel.relativeTime(account.qrExpiresAt) {
                        Text("The linking window closes \(expires).").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
            } else if account.status == "not_linked" && account.qrExpiresAt == nil {
                VStack(alignment: .leading, spacing: 8) {
                    Text("The QR code expired before it was scanned.").font(.callout)
                    HStack(spacing: 8) {
                        Button { Task { await model.connect(account.id) } } label: { Label("Show a new QR code", systemImage: "qrcode") }
                            .buttonStyle(FilledButton(color: Theme.brand))
                        Button("Not now") { model.linkingAccountId = nil }
                            .buttonStyle(PillButton(color: Theme.slate))
                    }
                }
            } else {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Waiting for WhatsApp to issue a QR code…").font(.callout)
                }
            }
        }
    }
}

struct AddAccountButton: View {
    var action: () -> Void

    var body: some View {
        Button(action: action) { Label("Add WhatsApp account", systemImage: "plus.circle.fill") }
            .buttonStyle(PillButton(color: Theme.blue))
            .help("Link another WhatsApp number")
    }
}

// MARK: Events

struct EventsCard: View {
    @ObservedObject var model: RelayModel
    var limit = 6

    var body: some View {
        Card(title: "Recent events", symbol: "list.bullet.rectangle.fill", tint: Theme.orange) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(model.allEvents.suffix(limit).reversed(), id: \.self) { event in
                    let info = RelayModel.describeEvent(event)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: info.symbol).font(.caption.weight(.bold)).foregroundStyle(info.color).frame(width: 14)
                        if model.isMultiAccount, let name = model.label(forAccountId: event.account) {
                            Text(name).font(.caption.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                        }
                        Text(info.text).font(.callout).lineLimit(1).help(info.text)
                        Spacer(minLength: 6)
                        Text(RelayModel.relativeTime(event.at) ?? "").font(.caption).foregroundStyle(.secondary).fixedSize()
                    }
                }
            }
        }
    }
}

// MARK: Footer

struct FooterView: View {
    @ObservedObject var model: RelayModel
    var showWindow: (() -> Void)?

    var body: some View {
        HStack(spacing: 6) {
            Toggle("Launch at login", isOn: Binding(get: { model.launchAtLogin }, set: { model.launchAtLogin = $0 }))
                .toggleStyle(.checkbox).font(.callout)
            Spacer()
            Button { Task { await model.restartService() } } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(PillButton(color: Theme.slate)).help("Restart the background service on \(RelayConfig.whereLabel)")
            Button { model.openLog() } label: { Image(systemName: "doc.text.magnifyingglass") }
                .buttonStyle(PillButton(color: Theme.slate)).help("Open the service log")
            Button { SetupWindow.show() } label: { Image(systemName: "wrench.and.screwdriver") }
                .buttonStyle(PillButton(color: Theme.teal))
                .help("Setup wizard: WhatsApp, where it runs, assistant replies, ChatGPT, install and uninstall")
            Button { AboutWindow.show() } label: {
                Label("About", systemImage: Updates.shared.available ? "arrow.down.circle.fill" : "info.circle").fixedSize()
            }
            .buttonStyle(PillButton(color: Theme.purple))
            .help("About, updates and share with a friend")
            if let showWindow {
                Button { showWindow() } label: { Image(systemName: "macwindow") }
                    .buttonStyle(PillButton(color: Theme.slate)).help("Open in a window")
            }
            Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }
                .buttonStyle(PillButton(color: Theme.slate)).help("Quit the menu bar app (the service keeps running)")
        }
    }
}

// MARK: Screens

/// Dropdown from the menu bar icon.
struct MenuContent: View {
    @ObservedObject var model: RelayModel
    var openWindow: () -> Void
    var addAccount: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HeaderView(model: model)
            NoticeView(model: model)
            if model.serviceError == nil {
                ForEach(model.accounts) { account in
                    AccountCard(model: model, account: account, compact: model.isMultiAccount, showQR: openWindow)
                }
                if model.accounts.first(where: { $0.main })?.hasCreds == true {
                    AddAccountButton(action: addAccount)
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles").foregroundStyle(Theme.purple)
                        Text(model.assistantSummary ?? "Assistant replies").font(.callout).lineLimit(1)
                        Spacer(minLength: 4)
                        Button { SetupWindow.show() } label: { Label("Set up", systemImage: "wand.and.stars").fixedSize() }
                            .buttonStyle(FilledButton(color: Theme.purple))
                            .help("Setup wizard: WhatsApp, where it runs, assistant replies, ChatGPT")
                    }
                    .task { if model.assistant == nil { await model.loadAssistant() } }
                }
            }
            if !model.allEvents.isEmpty {
                EventsCard(model: model, limit: model.isMultiAccount ? 3 : 4)
            }
            FooterView(model: model, showWindow: openWindow)
        }
        .padding(14)
        .frame(width: 420)
    }
}

/// Standalone window: shown on login when broken, for QR linking and adding accounts.
struct MainWindowView: View {
    @ObservedObject var model: RelayModel
    var addAccount: () -> Void = {}
    @State private var contentHeight: CGFloat = 600

    /// Tall content scrolls instead of running off the screen.
    private var maxHeight: CGFloat { (NSScreen.main?.visibleFrame.height ?? 900) - 60 }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HeaderView(model: model)
                NoticeView(model: model)
                if let linking = model.linkingAccount {
                    LinkCard(model: model, account: linking)
                }
                if model.serviceError == nil {
                    ForEach(model.accounts) { account in
                        AccountCard(model: model, account: account, showQR: {})
                    }
                    if model.accounts.first(where: { $0.main })?.hasCreds == true {
                        AddAccountButton(action: addAccount)
                        AssistantCard(model: model)
                        VoiceCard()
                    }
                }
                // Talks to the server over ssh, not the tunnel, so it stays usable while the tunnel is down.
                if RelayConfig.remote != nil && DemoData.scene == nil {
                    RemoteAccessCard()
                }
                if !model.allEvents.isEmpty {
                    EventsCard(model: model, limit: 10)
                }
                FooterView(model: model)
            }
            .padding(18)
            .background(GeometryReader { proxy in
                Color.clear.preference(key: ContentHeightKey.self, value: proxy.size.height)
            })
        }
        .onPreferenceChange(ContentHeightKey.self) { contentHeight = $0 }
        .frame(width: 480, height: min(contentHeight, maxHeight))
    }
}

struct ContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
