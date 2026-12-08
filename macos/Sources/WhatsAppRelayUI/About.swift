import AppKit
import SwiftUI

enum Project {
    static let repo = "andrewbakercloudscale/whatsapp-relay-ui"
    static let repoPage = URL(string: "https://github.com/\(repo)")!
    static let issues = URL(string: "https://github.com/\(repo)/issues")!
    static let help = URL(string: "https://github.com/\(repo)#readme")!
    static let releases = URL(string: "https://github.com/\(repo)/commits/main")!
    static let licence = URL(string: "https://github.com/\(repo)/blob/main/LICENSE")!
    static let upstream = URL(string: "https://github.com/abuiles/codex-whatsapp-relay")!
    static let linkedIn = URL(string: "https://www.linkedin.com/in/andrew-baker-ninja/")!
    static let blog = URL(string: "https://andrewbaker.ninja/")!
    static let cloudScale = URL(string: "https://cloudscale.consulting/")!
    static let gitHubProfile = URL(string: "https://github.com/andrewbakercloudscale")!
    static let installCommand = "curl -fsSL https://raw.githubusercontent.com/\(repo)/main/get.sh | bash"
}

/// "Share with a friend": an install message through the Mac's own share menu (Messages,
/// Mail, WhatsApp, AirDrop, Notes and anything else that takes text).
@MainActor
enum ShareApp {
    static let subject = "WhatsApp Relay UI: keep Codex and Claude connected to your WhatsApp"

    static var message: String {
        """
        I've been using WhatsApp Relay UI, a free Mac menu bar app that keeps OpenAI Codex and Anthropic Claude connected to WhatsApp: always on, one or several numbers, a green/red status icon, a QR screen to link, and an alert when it drops.

        To install it (macOS 14 or later, with Node 20 and Xcode command line tools):
        1. Open Terminal: press Cmd+Space, type Terminal, press Return.
        2. Copy just this one line, paste it into Terminal and press Return.

        \(Project.installCommand)

        Run the same line again any time to update. Then restart Codex or Claude.

        More, and the source code: \(Project.repoPage.absoluteString)
        """
    }

    private static let delegate = PickerDelegate()

    /// Opens the share menu under the mouse, in the window that was clicked.
    static func show() {
        guard let window = NSApp.keyWindow ?? NSApp.windows.first(where: \.isVisible), let view = window.contentView else {
            copy()
            return
        }
        let point = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let picker = NSSharingServicePicker(items: [message])
        picker.delegate = delegate
        picker.show(relativeTo: NSRect(x: point.x, y: point.y, width: 1, height: 1), of: view, preferredEdge: .minY)
    }

    static func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(message, forType: .string)
    }

    private final class PickerDelegate: NSObject, NSSharingServicePickerDelegate {
        // macOS's share menu has no Copy for plain text; put one first, for pasting anywhere.
        func sharingServicePicker(_ picker: NSSharingServicePicker, sharingServicesForItems items: [Any],
                                  proposedSharingServices proposed: [NSSharingService]) -> [NSSharingService] {
            let image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy") ?? NSImage()
            let copy = NSSharingService(title: "Copy to Clipboard", image: image, alternateImage: nil) {
                MainActor.assumeIsolated { ShareApp.copy() }
            }
            return [copy] + proposed
        }

        func sharingServicePicker(_ picker: NSSharingServicePicker, didChoose service: NSSharingService?) {
            service?.subject = MainActor.assumeIsolated { ShareApp.subject }
        }
    }
}

/// Who made it, where it comes from, which version this is.
struct AboutView: View {
    @ObservedObject var updates = Updates.shared
    @State private var copied = false
    @State private var shareCopied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                hero
                updatesCard
                SetupCard()
                author
                project
                details
                Text("Copyright © 2026 Andrew Baker. Built on codex-whatsapp-relay by Adolfo Builes. Free and open source under the MIT licence.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
        }
        .frame(width: 540)
        .frame(minHeight: 480, idealHeight: 720)
    }

    private var hero: some View {
        HStack(spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 84, height: 84)
            VStack(alignment: .leading, spacing: 4) {
                Text("WhatsApp Relay UI").font(.largeTitle.weight(.bold))
                Text("Version \(AppInfo.version) (\(AppInfo.commit))").font(.title3.weight(.medium)).monospacedDigit()
                    .foregroundStyle(Theme.brand)
                Text("Keeps OpenAI Codex and Anthropic Claude connected to your WhatsApp, on one number or several: one always running service, a status icon in the menu bar, a QR screen to link, and an alert when it drops.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button { ShareApp.show() } label: { Label("Share with a friend", systemImage: "square.and.arrow.up") }
                        .buttonStyle(FilledButton(color: Theme.blue))
                        .help("Send the one line install by Messages, WhatsApp, Mail or AirDrop")
                    Button {
                        ShareApp.copy()
                        shareCopied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { shareCopied = false }
                    } label: {
                        Label(shareCopied ? "Copied" : "Copy message", systemImage: shareCopied ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(PillButton(color: Theme.blue))
                    .help(Project.installCommand)
                }
                .padding(.top, 4)
            }
        }
    }

    private var updatesCard: some View {
        Card(title: "Updates", symbol: "arrow.down.circle", tint: Theme.blue) {
            HStack(spacing: 12) {
                Image(systemName: statusSymbol).font(.title).foregroundStyle(statusColor)
                VStack(alignment: .leading, spacing: 3) {
                    if updates.available && updates.state != .installing {
                        versionLine("New", updates.newest, Theme.blue)
                        versionLine("You have", updates.current, .primary)
                        Text(updates.checkedText).font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(status).font(.body.weight(.semibold)).foregroundStyle(statusColor)
                        Text("You have \(AppInfo.version) · \(updates.checkedText)")
                            .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if updates.available && updates.state != .installing {
                    Button { updates.confirmInstall() } label: { Label("Update now", systemImage: "arrow.down.circle") }
                        .buttonStyle(FilledButton(color: Theme.green))
                } else {
                    Button { updates.check() } label: {
                        if updates.state == .checking || updates.state == .installing {
                            HStack(spacing: 7) {
                                ProgressView().controlSize(.small)
                                Text(updates.state == .installing ? "Updating…" : "Checking…")
                            }
                        } else {
                            Label("Check for updates", systemImage: "arrow.clockwise")
                        }
                    }
                    .buttonStyle(FilledButton(color: Theme.blue))
                    .disabled(updates.state == .checking || updates.state == .installing)
                }
            }
            HStack(spacing: 8) {
                Button { NSWorkspace.shared.open(Project.releases) } label: { Label("All changes", systemImage: "list.bullet") }
                    .buttonStyle(PillButton(color: Theme.blue))
                if updates.available {
                    Button { updates.check() } label: { Label("Check again", systemImage: "arrow.clockwise") }
                        .buttonStyle(PillButton(color: Theme.blue))
                        .disabled(updates.state == .checking || updates.state == .installing)
                }
            }
            if updates.state == .installing {
                Text(updates.progress).font(.callout.monospaced()).foregroundStyle(Theme.teal)
            }
            if case .failed(let why) = updates.state {
                Text(why).font(.callout).foregroundStyle(Theme.red).fixedSize(horizontal: false, vertical: true)
            }
            if !updates.changes.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("New since yours").font(.callout.weight(.semibold))
                    ForEach(updates.changes.prefix(8)) { change in
                        HStack(spacing: 8) {
                            Text(change.sha).font(.caption.monospaced()).foregroundStyle(Theme.purple)
                            Text(change.title).font(.caption).lineLimit(1)
                            Spacer(minLength: 4)
                            if let date = change.date {
                                Text(RelativeDateTimeFormatter().localizedString(for: date, relativeTo: Date()))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.blue.opacity(0.08)))
            }
            Text("Checks run 5 seconds after launch and every 6 hours. Update runs the one line installer: it pulls GitHub's latest, rebuilds the app and restarts the service. WhatsApp stays linked.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var status: String {
        if updates.state == .installing { return "Updating…" }
        switch updates.state {
        case .checking: return "Checking…"
        case .failed: return "Could not check"
        default: return updates.lastCheck == nil ? "Not checked yet" : "Up to date"
        }
    }

    private var statusSymbol: String {
        if updates.available { return "arrow.down.circle.fill" }
        if case .failed = updates.state { return "exclamationmark.triangle.fill" }
        return updates.lastCheck == nil ? "questionmark.circle" : "checkmark.circle.fill"
    }

    private var statusColor: Color {
        if updates.available { return Theme.blue }
        if case .failed = updates.state { return Theme.red }
        return updates.lastCheck == nil ? .primary : Theme.green
    }

    /// "New  1.0.56 (119aac5)", with the date on a line of its own.
    private func versionLine(_ label: String, _ value: String, _ color: Color) -> some View {
        let parts = value.components(separatedBy: " · ")
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label).frame(width: 66, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(parts[0]).monospacedDigit()
                if parts.count > 1 {
                    Text(parts.dropFirst().joined(separator: " · ")).font(.callout).monospacedDigit().opacity(0.75)
                }
            }
            .fixedSize()
        }
        .font(.body.weight(.semibold))
        .foregroundStyle(color)
    }

    private var author: some View {
        Card(title: "Made by", symbol: "person.crop.circle", tint: Theme.purple) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Andrew Baker").font(.title3.weight(.semibold))
                Text("Group Chief Information Officer at Capitec Bank, and the person behind CloudScale Consulting. He writes about technology, leadership and the tools he builds at andrewbaker.ninja.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text("WhatsApp Relay UI started when Codex's WhatsApp link went quiet for nine days and nothing said so.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 6) {
                linkRow("LinkedIn", "linkedin.com/in/andrew-baker-ninja", "person.2.fill", Theme.linkedIn, Project.linkedIn)
                linkRow("Blog", "andrewbaker.ninja", "text.book.closed.fill", Theme.green, Project.blog)
                linkRow("CloudScale Consulting", "cloudscale.consulting", "cloud.fill", Theme.blue, Project.cloudScale)
                linkRow("GitHub", "github.com/andrewbakercloudscale", "chevron.left.forwardslash.chevron.right", Theme.slate, Project.gitHubProfile)
            }
        }
    }

    private var project: some View {
        Card(title: "The project", symbol: "shippingbox", tint: Theme.amber) {
            VStack(spacing: 6) {
                linkRow("Help", "The README on GitHub", "questionmark.circle.fill", Theme.blue, Project.help)
                linkRow("Source code", "github.com/\(Project.repo)", "curlybraces", Theme.purple, Project.repoPage)
                linkRow("Report a problem", "Open a GitHub issue", "exclamationmark.bubble.fill", Theme.orange, Project.issues)
                linkRow("Built on", "codex-whatsapp-relay by Adolfo Builes", "arrow.triangle.branch", Theme.teal, Project.upstream)
                linkRow("Licence", "MIT", "checkmark.seal.fill", Theme.green, Project.licence)
            }
            Text(RelayConfig.remote.map { "The service runs on \($0) and your messages stay there and on this Mac. It talks only to WhatsApp; its admin API listens on the server's 127.0.0.1 behind a token, reached through an ssh tunnel. Message previews are shown here and never written to disk by the service." }
                 ?? "Your messages stay on this Mac. The service talks only to WhatsApp, and the admin API listens on 127.0.0.1 behind a token. Message previews are shown here and never written to disk by the service.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var details: some View {
        Card(title: "Details", symbol: "info.circle", tint: Theme.slate,
             trailing: AnyView(Button {
                 NSPasteboard.general.clearContents()
                 NSPasteboard.general.setString(detailText, forType: .string)
                 copied = true
                 DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
             } label: {
                 Label(copied ? "Copied" : "Copy details", systemImage: copied ? "checkmark" : "doc.on.doc")
             }
             .buttonStyle(PillButton(color: Theme.purple)))) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                ForEach(rows, id: \.0) { row in
                    GridRow {
                        Text(row.0).font(.callout).foregroundStyle(.secondary)
                        Text(row.1).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            HStack(spacing: 8) {
                Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: Bundle.main.bundlePath)]) } label: {
                    Label("Show the app in Finder", systemImage: "folder")
                }
                .buttonStyle(PillButton(color: Theme.blue))
                Button { NSWorkspace.shared.open(RelayConfig.dataDir) } label: {
                    Label("Open the data folder", systemImage: "externaldrive")
                }
                .buttonStyle(PillButton(color: Theme.amber))
            }
        }
    }

    private var rows: [(String, String)] {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return [
            ("Version", "\(AppInfo.version) (\(AppInfo.commit))"),
            ("Built", AppInfo.built?.formatted(date: .abbreviated, time: .shortened) ?? "?"),
            ("Installed at", Bundle.main.bundlePath),
            ("Built from", AppInfo.source ?? "?"),
            ("Data folder", RelayConfig.dataDir.path),
            ("Service", RelayConfig.remote.map { "systemd whatsapp-relay on \($0), ssh tunnel \(RelayConfig.tunnelLabel) to 127.0.0.1:\(RelayConfig.port)" }
                ?? "\(RelayConfig.launchdLabel), 127.0.0.1:\(RelayConfig.port)"),
            ("macOS", "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"),
        ]
    }

    private var detailText: String {
        (["WhatsApp Relay UI"] + rows.map { "\($0.0): \($0.1)" } + ["Source: \(Project.repoPage.absoluteString)"]).joined(separator: "\n")
    }

    private func linkRow(_ title: String, _ detail: String, _ symbol: String, _ color: Color, _ url: URL) -> some View {
        Button { NSWorkspace.shared.open(url) } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.body.weight(.semibold)).foregroundStyle(color).frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.callout.weight(.semibold)).foregroundStyle(.primary)
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "arrow.up.right").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8).fill(color.opacity(0.08)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(url.absoluteString)
    }
}

/// About in its own window, like a normal Mac app's About box.
@MainActor
enum AboutWindow {
    private static var window: NSWindow?

    static func show() {
        for panel in NSApp.windows where panel.className.contains("MenuBarExtra") && panel.isVisible {
            panel.close()
        }
        if Updates.shared.lastCheck == nil { Updates.shared.check() }
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: AboutView()))
            w.title = "About WhatsApp Relay UI"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.isReleasedWhenClosed = false
            w.setContentSize(NSSize(width: 540, height: 720))
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
