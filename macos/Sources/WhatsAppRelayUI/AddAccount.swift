import AppKit
import SwiftUI

/// Its own window, in three steps: name the account, scan its QR code, linked.
struct AddAccountView: View {
    @ObservedObject var model: RelayModel
    var close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            hero
            StepIndicator(step: model.wizardStep)
                .padding(.top, 18)
            Group {
                switch model.wizardStep {
                case .name: NameStep(model: model, close: close)
                case .scan: ScanStep(model: model, close: close)
                case .done: DoneStep(model: model, close: close)
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 22)
            .padding(.bottom, 26)
            .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity),
                                    removal: .move(edge: .leading).combined(with: .opacity)))
        }
        .frame(width: 460)
        .animation(.spring(response: 0.45, dampingFraction: 0.85), value: model.wizardStep)
    }

    private var hero: some View {
        ZStack {
            LinearGradient(colors: [Theme.brand.opacity(0.20), Theme.teal.opacity(0.08), .clear],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            VStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(LinearGradient(colors: [Color(hex: "#25D366"), Color(hex: "#128C7E")],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 64, height: 64)
                        .shadow(color: Color(hex: "#25D366").opacity(0.45), radius: 12, y: 5)
                    Image(systemName: heroSymbol)
                        .font(.system(size: 27, weight: .semibold))
                        .foregroundStyle(.white)
                        .contentTransition(.symbolEffect(.replace))
                        .symbolEffect(.bounce, value: model.wizardStep == .done)
                }
                Text(heroTitle).font(.title2.weight(.bold))
                Text(heroSubtitle)
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 36)
            }
            .padding(.top, 34)
            .padding(.bottom, 6)
        }
    }

    private var heroSymbol: String {
        switch model.wizardStep {
        case .name: return "person.crop.circle.badge.plus"
        case .scan: return "qrcode.viewfinder"
        case .done: return "checkmark"
        }
    }

    private var heroTitle: String {
        switch model.wizardStep {
        case .name: return "Add a WhatsApp account"
        case .scan: return "Scan with the \(model.wizardAccount?.label ?? "new") phone"
        case .done: return "\(model.wizardAccount?.label ?? "Account") is linked"
        }
    }

    private var heroSubtitle: String {
        switch model.wizardStep {
        case .name: return "Link another number, like a work phone or a WhatsApp Business account. Codex and Claude can then read and send from it."
        case .scan: return "Use the phone that has the number you want to add."
        case .done: return "Messages are syncing now. It has its own card in the menu bar app."
        }
    }
}

// MARK: Steps

private struct StepIndicator: View {
    let step: RelayModel.WizardStep
    private let titles = ["Name", "Scan", "Done"]

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<3, id: \.self) { index in
                let reached = index <= step.rawValue
                HStack(spacing: 6) {
                    ZStack {
                        Circle().fill(reached ? Theme.brand : Theme.slate.opacity(0.18)).frame(width: 20, height: 20)
                        if index < step.rawValue {
                            Image(systemName: "checkmark").font(.system(size: 10, weight: .heavy)).foregroundStyle(.white)
                        } else {
                            Text("\(index + 1)").font(.system(size: 11, weight: .bold))
                                .foregroundStyle(reached ? .white : .secondary)
                        }
                    }
                    Text(titles[index]).font(.caption.weight(.semibold))
                        .foregroundStyle(reached ? .primary : .secondary)
                }
                if index < 2 {
                    Capsule().fill(index < step.rawValue ? Theme.brand : Theme.slate.opacity(0.2))
                        .frame(width: 34, height: 3)
                }
            }
        }
    }
}

private struct NameStep: View {
    @ObservedObject var model: RelayModel
    var close: () -> Void
    @FocusState private var focused: Bool
    private let suggestions = ["Work", "Business", "Personal", "Shop"]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("What should we call it?").font(.headline)
            TextField("e.g. Work", text: $model.wizardName)
                .textFieldStyle(.plain)
                .font(.title3)
                .padding(.horizontal, 14).padding(.vertical, 11)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.cardFill))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(focused ? Theme.brand : Theme.cardStroke.opacity(0.6), lineWidth: focused ? 2 : 1))
                .focused($focused)
                .onSubmit(create)

            HStack(spacing: 6) {
                ForEach(suggestions.filter { name in !model.accounts.contains { $0.label == name } }, id: \.self) { name in
                    Button { model.wizardName = name } label: { Text(name) }
                        .buttonStyle(PillButton(color: model.wizardName == name ? Theme.brand : Theme.slate))
                }
            }

            Text("You use the name to pick the account, e.g. \u{201C}send this from my \(displayName) WhatsApp\u{201D}.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ErrorLine(text: model.wizardError)

            HStack {
                Button(action: close) { Label("Cancel", systemImage: "xmark") }.buttonStyle(PillButton(color: Theme.red)).keyboardShortcut(.cancelAction)
                Spacer()
                Button(action: create) {
                    HStack(spacing: 6) {
                        if model.wizardBusy { ProgressView().controlSize(.small).tint(.white) }
                        Text("Continue")
                        Image(systemName: "arrow.right")
                    }
                    .frame(minWidth: 120)
                }
                .buttonStyle(FilledButton(color: Theme.brand))
                .keyboardShortcut(.defaultAction)
                .disabled(trimmed.isEmpty || model.wizardBusy)
            }
            .padding(.top, 4)
        }
        .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { focused = true } }
    }

    private var trimmed: String { model.wizardName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var displayName: String { trimmed.isEmpty ? "Work" : trimmed }
    private func create() { Task { await model.wizardCreate() } }
}

private struct ScanStep: View {
    @ObservedObject var model: RelayModel
    var close: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            qrPanel

            VStack(alignment: .leading, spacing: 10) {
                Instruction(number: 1, text: "Open **WhatsApp** on the phone with the new number")
                Instruction(number: 2, text: "Tap **Settings**, then **Linked devices**")
                Instruction(number: 3, text: "Tap **Link a device** and point the camera at this code")
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            ErrorLine(text: model.wizardError)

            HStack {
                Button {
                    Task { await model.wizardCancel(); close() }
                } label: { Label("Cancel", systemImage: "xmark") }
                .buttonStyle(PillButton(color: Theme.red))
                .keyboardShortcut(.cancelAction)
                Spacer()
                if model.wizardAccount?.qr != nil {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Waiting for the scan…").font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder private var qrPanel: some View {
        let account = model.wizardAccount
        VStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.12), radius: 14, y: 6)
                if let qr = account?.qr {
                    QRCodeView(payload: qr).padding(6)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        .id(qr)
                } else if let duplicate = model.wizardDuplicate {
                    blocked(symbol: "exclamationmark.triangle.fill", color: Theme.amber,
                            title: "Already linked", detail: duplicate.components(separatedBy: ";").first ?? duplicate)
                } else if model.wizardExpired {
                    blocked(symbol: "clock.badge.xmark", color: Theme.amber,
                            title: "The code expired", detail: "It was not scanned within 3 minutes.")
                } else {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Getting a code from WhatsApp…").font(.callout).foregroundStyle(Color.black.opacity(0.55))
                    }
                }
            }
            .frame(width: 250, height: 250)
            .animation(.easeInOut(duration: 0.25), value: account?.qr)

            if let expires = RelayModel.date(account?.qrExpiresAt), account?.qr != nil {
                Countdown(until: expires)
            }
        }
    }

    private func blocked(symbol: String, color: Color, title: String, detail: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 34)).foregroundStyle(color)
            Text(title).font(.headline).foregroundStyle(Color.black.opacity(0.85))
            Text(detail).font(.caption).foregroundStyle(Color.black.opacity(0.55))
                .multilineTextAlignment(.center).padding(.horizontal, 18)
            Button { Task { await model.wizardNewCode() } } label: { Label("New code", systemImage: "arrow.clockwise") }
                .buttonStyle(FilledButton(color: Theme.brand))
                .disabled(model.wizardBusy)
        }
    }
}

private struct DoneStep: View {
    @ObservedObject var model: RelayModel
    var close: () -> Void
    @State private var appeared = false

    var body: some View {
        let account = model.wizardAccount
        VStack(spacing: 16) {
            if let user = account?.user {
                HStack(spacing: 12) {
                    SymbolTile(symbol: "phone.fill", color: Theme.brand, size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(RelayModel.prettyUser(user)).font(.title3.weight(.semibold).monospacedDigit())
                        Text(account?.userName ?? account?.label ?? "").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Pill(text: "Connected", color: Theme.green, large: true)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.cardFill))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.green.opacity(0.4), lineWidth: 1.5))
                .scaleEffect(appeared ? 1 : 0.92)
                .opacity(appeared ? 1 : 0)
            }

            VStack(alignment: .leading, spacing: 8) {
                Label("Ask Codex or Claude about \u{201C}my \(account?.label ?? "new") WhatsApp\u{201D}", systemImage: "sparkles")
                Label("Older chats arrive over the next few minutes", systemImage: "arrow.down.circle")
                Label("You get an alert if it ever drops", systemImage: "bell.badge")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.green.opacity(0.07)))

            Button(action: close) { Text("Done").frame(maxWidth: .infinity) }
                .buttonStyle(FilledButton(color: Theme.brand))
                .keyboardShortcut(.defaultAction)
        }
        .onAppear {
            withAnimation(.spring(response: 0.5, dampingFraction: 0.6)) { appeared = true }
            NSSound(named: "Glass")?.play()
        }
    }
}

// MARK: Pieces

private struct Instruction: View {
    let number: Int
    let text: LocalizedStringKey

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Theme.brand)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Theme.brand.opacity(0.14)))
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
            Text(text).font(.callout)
        }
    }
}

private struct Countdown: View {
    let until: Date
    private let window: TimeInterval = 180

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = max(0, until.timeIntervalSince(context.date))
            VStack(spacing: 4) {
                ProgressView(value: remaining, total: window)
                    .tint(remaining < 30 ? Theme.amber : Theme.brand)
                    .frame(width: 250)
                Text("Code works for another \(Int(remaining) / 60):\(String(format: "%02d", Int(remaining) % 60))")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }
}

private struct ErrorLine: View {
    let text: String?

    var body: some View {
        if let text {
            Label(text, systemImage: "exclamationmark.circle.fill")
                .font(.callout).foregroundStyle(Theme.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
