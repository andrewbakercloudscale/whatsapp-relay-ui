import SwiftUI

/// How the assistant (Dot, Codex, Claude) replies; GET/PUT /v1/assistant on the relay.
struct AssistantSettings: Decodable, Equatable {
    struct Rules: Decodable, Equatable {
        var allowSend: Bool
        var signature: String
    }
    var replyFrom: String
    var accounts: [String: Rules]

    static let sameNumber = "same"

    func rules(_ id: String) -> Rules { accounts[id] ?? Rules(allowSend: true, signature: "") }
}

/// One card that answers three questions: which number replies, which numbers never,
/// and what the reply is signed with. The relay enforces it, so it holds for every client.
struct AssistantCard: View {
    @ObservedObject var model: RelayModel

    var body: some View {
        Card(title: "Assistant replies", symbol: "sparkles", tint: Theme.purple) {
            if let settings = model.assistant {
                content(settings)
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Loading…").font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .task { await model.loadAssistant() }
    }

    @ViewBuilder
    private func content(_ settings: AssistantSettings) -> some View {
        Text("What Dot, Codex and Claude do when they send a WhatsApp message for you. Messages you type on your phone are never changed.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

        VStack(alignment: .leading, spacing: 4) {
            Text("Reply from").font(.callout.weight(.semibold))
            Picker("Reply from", selection: Binding(
                get: { settings.replyFrom },
                set: { value in Task { await model.saveAssistant(["replyFrom": value]) } }
            )) {
                Text("The number the message came in on").tag(AssistantSettings.sameNumber)
                ForEach(model.accounts.filter { settings.rules($0.id).allowSend }) { account in
                    Text("Always \(account.label)\(account.user.map { " · \(RelayModel.prettyUser($0))" } ?? "")").tag(account.id)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            Text(replyFromHelp(settings)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }

        Divider()

        ForEach(model.accounts) { account in
            AssistantAccountRow(model: model, account: account, rules: settings.rules(account.id),
                                isReplyNumber: settings.replyFrom == account.id)
        }

        if let error = model.assistantError {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.callout).foregroundStyle(Theme.red).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func replyFromHelp(_ settings: AssistantSettings) -> String {
        if settings.replyFrom == AssistantSettings.sameNumber {
            return "Someone writes to your Work number, the reply comes from Work. Numbers switched off below are never used."
        }
        let name = model.account(settings.replyFrom)?.label ?? settings.replyFrom
        return "Every reply comes from \(name), even to people who wrote to another of your numbers (they get a message from \(name), in a new chat if they have not had one with it)."
    }
}

private struct AssistantAccountRow: View {
    @ObservedObject var model: RelayModel
    let account: AccountStatus
    let rules: AssistantSettings.Rules
    let isReplyNumber: Bool
    @State private var signature = ""
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(account.label).font(.callout.weight(.semibold))
                    if let user = account.user {
                        Text(RelayModel.prettyUser(user)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if isReplyNumber {
                    Label("Every reply comes from here", systemImage: "checkmark.seal.fill")
                        .font(.caption.weight(.semibold)).foregroundStyle(Theme.purple)
                        .help("To switch it off, pick another number under Reply from first.")
                } else {
                    Toggle("Assistant may send from it", isOn: Binding(
                        get: { rules.allowSend },
                        set: { value in Task { await model.saveAssistant(["accounts": [account.id: ["allowSend": value]]]) } }
                    ))
                    .toggleStyle(.switch).controlSize(.small).font(.caption)
                    .help("Off: the assistant can still read this number but never sends from it (e.g. your personal number).")
                }
            }
            if rules.allowSend {
                TextField("Signature, e.g. Andrew's AI Assistant (optional)", text: $signature)
                    .textFieldStyle(.roundedBorder).font(.callout)
                    .focused($editing)
                    .onSubmit { save() }
                    .onChange(of: editing) { _, now in if !now { save() } }
                if !rules.signature.isEmpty {
                    Text("Replies end with: — \(rules.signature)").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .onAppear { signature = rules.signature }
        .onChange(of: rules.signature) { _, value in if !editing { signature = value } }
    }

    private func save() {
        let clean = signature.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean != rules.signature else { return }
        Task { await model.saveAssistant(["accounts": [account.id: ["signature": clean]]]) }
    }
}
