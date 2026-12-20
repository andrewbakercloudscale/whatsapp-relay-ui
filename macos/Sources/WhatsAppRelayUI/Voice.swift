import AVFoundation
import SwiftUI

/// Voice notes in a natural voice: GET/PUT /v1/tts on the relay. Keys go to the relay and
/// never come back; the app only learns whether one is set and its last four characters.
struct VoiceSettings: Decodable, Equatable {
    struct Voice: Decodable, Equatable, Hashable { let id: String; let label: String; let styled: Bool? }
    struct Provider: Decodable, Equatable {
        let hasKey: Bool
        let keySource: String
        let keyHint: String
        let voice: String
        let style: String
        let voices: [Voice]
        let keyPage: String
    }
    let provider: String
    let speed: Double
    let providers: [String: Provider]
    let openaiShutdown: String?

    func current(_ name: String) -> Provider? { providers[name] }
}

struct VoicePreview: Decodable {
    let audio: String
    let seconds: Int?
    let provider: String
    let voice: String
    let styled: Bool
}

struct VoiceCard: View {
    @State private var settings: VoiceSettings?
    @State private var error: String?
    @State private var keyDraft = ""
    @State private var styleDraft = ""
    @State private var speedDraft = 1.0
    @State private var sample = "Hi! This is how your assistant sounds on WhatsApp."
    @State private var busy = false
    @State private var playing = false
    @State private var lastPreview: String?
    @State private var player: AVAudioPlayer?
    @FocusState private var editingStyle: Bool

    private let client = RelayClient()
    private static let names = ["together": "Together AI", "openai": "OpenAI"]

    var body: some View {
        Card(title: "Voice notes", symbol: "waveform", tint: Theme.orange) {
            if let settings {
                content(settings)
            } else if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(Theme.red).fixedSize(horizontal: false, vertical: true)
                Button("Try again") { Task { await load() } }.buttonStyle(PillButton(color: Theme.orange))
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Loading…").font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .task { await load() }
    }

    @ViewBuilder
    private func content(_ settings: VoiceSettings) -> some View {
        let name = settings.provider
        let provider = settings.current(name)

        Text("When Dot, Codex or Claude send a voice note, it is spoken by a natural cloud voice and arrives as a normal voice-note bubble.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

        Picker("Voice service", selection: Binding(
            get: { name },
            set: { value in save(["provider": value]) }
        )) {
            Text("Together AI").tag("together")
            Text("OpenAI").tag("openai")
        }
        .pickerStyle(.segmented)
        .labelsHidden()

        if name == "openai", let shutdown = settings.openaiShutdown {
            Label("OpenAI shuts this voice model down on \(shutdown), with no replacement yet. Together AI keeps working.", systemImage: "clock.badge.exclamationmark")
                .font(.caption).foregroundStyle(Theme.amber).fixedSize(horizontal: false, vertical: true)
        }

        if let provider {
            keySection(name, provider)
            Divider()
            voiceSection(name, provider)
        }

        if let error {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.callout).foregroundStyle(Theme.red).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func keySection(_ name: String, _ provider: VoiceSettings.Provider) -> some View {
        let label = Self.names[name] ?? name
        HStack(spacing: 6) {
            Image(systemName: provider.hasKey ? "key.fill" : "key")
                .foregroundStyle(provider.hasKey ? Theme.green : Theme.amber)
            Text(provider.hasKey
                 ? "\(label) key set (…\(provider.keyHint))\(provider.keySource == "environment" ? ", from the server's environment" : "")"
                 : "No \(label) key yet: voice notes cannot be made until you add one.")
                .font(.callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            Spacer()
            if provider.keySource == "saved" {
                Button("Remove") {
                    if confirmAlert("Remove the \(label) key?", "Voice notes through \(label) stop until you add a key again.", "Remove") {
                        save([name: ["apiKey": ""]])
                    }
                }
                .buttonStyle(.borderless).font(.caption).foregroundStyle(Theme.red)
            }
        }
        HStack(spacing: 6) {
            SecureField(provider.hasKey ? "Paste a new key to replace it" : "Paste your \(label) API key", text: $keyDraft)
                .textFieldStyle(.roundedBorder).font(.callout)
                .onSubmit(saveKey)
            Button("Save key", action: saveKey)
                .buttonStyle(FilledButton(color: Theme.orange))
                .disabled(keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
        }
        if let page = URL(string: provider.keyPage) {
            Button { NSWorkspace.shared.open(page) } label: {
                Label("Get a \(label) key", systemImage: "arrow.up.right.square")
            }
            .buttonStyle(.link).font(.caption)
        }
        Text("The key is stored on the relay\(RelayConfig.remote.map { " (\($0))" } ?? "") in its private settings file, and is never shown again.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func voiceSection(_ name: String, _ provider: VoiceSettings.Provider) -> some View {
        let selected = provider.voices.first { $0.id == provider.voice }
        let styled = selected?.styled ?? (name == "openai")

        VStack(alignment: .leading, spacing: 4) {
            Text("Voice").font(.callout.weight(.semibold))
            Picker("Voice", selection: Binding(
                get: { provider.voice },
                set: { value in save([name: ["voice": value]]) }
            )) {
                ForEach(provider.voices, id: \.self) { voice in Text(voice.label).tag(voice.id) }
                if selected == nil { Text(provider.voice).tag(provider.voice) }
            }
            .labelsHidden().pickerStyle(.menu)
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Style").font(.callout.weight(.semibold))
            TextField("e.g. warm and light, smiling; calm and slow", text: $styleDraft)
                .textFieldStyle(.roundedBorder).font(.callout)
                .focused($editingStyle)
                .onSubmit { saveStyle(name, provider) }
                .onChange(of: editingStyle) { _, now in if !now { saveStyle(name, provider) } }
            Text(styled
                 ? "Used when the assistant does not ask for a style of its own."
                 : "This voice reads plainly and ignores the style. Pick Aiden or Ryan (Together) or any OpenAI voice for a style.")
                .font(.caption).foregroundStyle(styled ? Color.secondary : Theme.amber).fixedSize(horizontal: false, vertical: true)
        }

        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Speed").font(.callout.weight(.semibold))
                Spacer()
                Text(String(format: "%.2g×", speedDraft)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { speedDraft }, set: { speedDraft = ($0 * 20).rounded() / 20 }), in: 0.5...2) { Text("Speed") } minimumValueLabel: {
                Image(systemName: "tortoise").font(.caption)
            } maximumValueLabel: {
                Image(systemName: "hare").font(.caption)
            } onEditingChanged: { editing in
                if !editing { save(["speed": speedDraft]) }
            }
            .labelsHidden()
        }

        Divider()

        VStack(alignment: .leading, spacing: 6) {
            Text("Try it").font(.callout.weight(.semibold))
            TextField("Something to say", text: $sample).textFieldStyle(.roundedBorder).font(.callout)
            HStack(spacing: 8) {
                Button(action: { preview(name, provider) }) {
                    Label(playing ? "Stop" : busy ? "Making it…" : "Play sample", systemImage: playing ? "stop.fill" : "play.fill")
                }
                .buttonStyle(FilledButton(color: Theme.orange))
                .disabled(!provider.hasKey || (busy && !playing) || sample.trimmingCharacters(in: .whitespaces).isEmpty)
                if busy && !playing { ProgressView().controlSize(.small) }
                if let lastPreview {
                    Text(lastPreview).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            if !provider.hasKey {
                Text("Add a key above to hear it.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear {
            styleDraft = provider.style
        }
        .onChange(of: provider.style) { _, value in if !editingStyle { styleDraft = value } }
    }

    // MARK: Actions

    private func load() async {
        if DemoData.scene != nil {
            settings = DemoData.voice
            speedDraft = settings?.speed ?? 1
            return
        }
        do {
            let loaded = try await client.voice()
            settings = loaded
            speedDraft = loaded.speed
            styleDraft = loaded.current(loaded.provider)?.style ?? ""
            error = nil
        } catch {
            self.error = "Could not load the voice settings: \(error.localizedDescription)"
        }
    }

    private func save(_ change: [String: Any]) {
        if DemoData.scene != nil { return }
        Task {
            busy = true
            defer { busy = false }
            do {
                let saved = try await client.saveVoice(change)
                let switched = saved.provider != settings?.provider
                settings = saved
                speedDraft = saved.speed
                if switched { styleDraft = saved.current(saved.provider)?.style ?? "" }
                error = nil
            } catch {
                self.error = "Could not save: \(error.localizedDescription)"
            }
        }
    }

    private func saveKey() {
        guard let name = settings?.provider else { return }
        let key = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        keyDraft = ""
        save([name: ["apiKey": key]])
    }

    private func saveStyle(_ name: String, _ provider: VoiceSettings.Provider) {
        let clean = styleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean != provider.style else { return }
        save([name: ["style": clean]])
    }

    private func preview(_ name: String, _ provider: VoiceSettings.Provider) {
        if playing {
            player?.stop()
            playing = false
            return
        }
        Task {
            busy = true
            defer { busy = false }
            do {
                let result = try await client.previewVoice([
                    "text": sample, "provider": name, "voice": provider.voice,
                    "style": styleDraft.trimmingCharacters(in: .whitespacesAndNewlines), "speed": speedDraft,
                ])
                guard let data = Data(base64Encoded: result.audio) else { throw RelayError.http(500, "no audio came back") }
                let player = try AVAudioPlayer(data: data)
                self.player = player
                player.play()
                playing = true
                lastPreview = "\(result.voice)\(result.styled ? ", styled" : "")\(result.seconds.map { ", \($0)s" } ?? "")"
                error = nil
                let length = player.duration
                Task {
                    try? await Task.sleep(for: .seconds(length + 0.2))
                    if self.player === player { playing = false }
                }
            } catch {
                self.error = "Could not make a sample: \(error.localizedDescription)"
            }
        }
    }
}
