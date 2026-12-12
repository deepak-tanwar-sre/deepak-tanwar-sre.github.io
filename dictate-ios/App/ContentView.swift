import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var engine: DictationEngine
    @State private var copied = false

    var body: some View {
        NavigationStack {
            List {
                if engine.showReturnHint && engine.phase == .recording {
                    Section {
                        Label("Listening. Go back to your app (tap ◀ at top-left), speak, then tap the mic on the Dictate keyboard to finish.",
                              systemImage: "arrow.uturn.backward.circle.fill")
                            .foregroundStyle(.orange)
                    }
                }

                Section {
                    HStack {
                        Spacer()
                        MicButton(phase: engine.phase, level: engine.level, enabled: engine.modelReady) {
                            engine.showReturnHint = false
                            engine.toggleRecording()
                        }
                        Spacer()
                    }
                    .listRowBackground(Color.clear)
                    Text(statusLine).font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                    if !engine.lastText.isEmpty {
                        Text(engine.lastText).textSelection(.enabled)
                        if !engine.lastRaw.isEmpty && engine.lastRaw != engine.lastText {
                            Text("Heard: \(engine.lastRaw)").font(.caption).foregroundStyle(.secondary)
                        }
                        Button(copied ? "Copied ✓" : "Copy") {
                            UIPasteboard.general.string = engine.lastText
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                        }
                    }
                    if let err = engine.lastError {
                        Text(err).font(.footnote).foregroundStyle(.red)
                    }
                }

                Section("Background session") {
                    Toggle("Keyboard ready in all apps", isOn: Binding(
                        get: { engine.sessionActive },
                        set: { on in
                            if on { try? engine.startSession() } else { engine.endSession() }
                        }))
                    Picker("Auto-stop after", selection: $engine.sessionMinutes) {
                        Text("5 min").tag(5); Text("15 min").tag(15); Text("1 hour").tag(60); Text("Never").tag(0)
                    }
                    Text("While on, the mic stays ready (orange dot) so the Dictate keyboard works instantly in WhatsApp and every other app. Audio is only processed when you tap the mic.")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section("Engine") {
                    Picker("Engine", selection: $engine.engineMode) {
                        Text("Cloud · best Hindi/Hinglish").tag("cloud")
                        Text("On-device · offline, private").tag("offline")
                    }
                    .pickerStyle(.segmented)

                    if engine.isCloud {
                        Picker("Cloud service", selection: $engine.cloudProvider) {
                            Text("Sarvam · made for Hinglish (recommended)").tag("sarvam")
                            Text("Groq · fastest Whisper").tag("groq")
                            Text("Gemini · slower on free tier").tag("gemini")
                        }
                        if engine.cloudProvider == "sarvam" {
                            SecureField("Paste Sarvam API key", text: $engine.sarvamKey)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Link("Get a Sarvam key → dashboard.sarvam.ai",
                                 destination: URL(string: "https://dashboard.sarvam.ai")!)
                                .font(.footnote)
                        }
                        if engine.cloudProvider != "gemini" {
                            SecureField(engine.cloudProvider == "groq" ? "Paste Groq API key" : "Groq key (optional, for AI cleanup)",
                                        text: $engine.groqKey)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Link("Get a free Groq key → console.groq.com/keys",
                                 destination: URL(string: "https://console.groq.com/keys")!)
                                .font(.footnote)
                        }
                        if engine.cloudProvider != "sarvam" {
                            SecureField(engine.cloudProvider == "groq" ? "Gemini key (optional, for Roman Hinglish)" : "Paste Gemini API key",
                                        text: $engine.apiKey)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        if engine.cloudProvider == "gemini" {
                            Picker("Gemini model", selection: $engine.cloudModel) {
                                ForEach(CloudTranscriber.models, id: \.id) { Text($0.label).tag($0.id) }
                            }
                            Link("Get a free key → aistudio.google.com/apikey",
                                 destination: URL(string: "https://aistudio.google.com/apikey")!)
                                .font(.footnote)
                        }
                        if engine.cloudProvider != "gemini" {
                            Toggle("AI cleanup (fix words, Hinglish, punctuation)", isOn: $engine.aiCleanup)
                            if engine.aiCleanup {
                                Picker("AI edit", selection: $engine.polish) {
                                    Text("Light · fix errors").tag(false)
                                    Text("Polish · also grammar").tag(true)
                                }
                                .pickerStyle(.segmented)
                            }
                        }
                        Button("Test connection") { engine.testCloud() }
                        if !engine.testResult.isEmpty {
                            Text(engine.testResult).font(.footnote)
                        }
                        Text("Free tiers. Audio is sent to the cloud service for transcription. Use On-device for full privacy.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Picker("Whisper model", selection: $engine.modelName) {
                            ForEach(DictationEngine.models, id: \.id) { Text($0.label).tag($0.id) }
                        }
                    }

                    if engine.isCloud || !engine.modelName.hasSuffix(".en") {
                        Picker("Language", selection: $engine.language) {
                            Text("Hinglish (Roman: \"Mera naam…\")").tag("hinglish")
                            Text("Hindi (हिंदी)").tag("hi"); Text("English").tag("en")
                            Text("Punjabi").tag("pa"); Text("Urdu").tag("ur")
                            Text("Spanish").tag("es"); Text("French").tag("fr")
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("Custom words (names, places…)", text: $engine.customWords)
                            .textInputAutocapitalization(.never)
                        Text("e.g. Deepak, Tanwar, Gurgaon. Spelled exactly your way.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Label(engine.modelStatus, systemImage: engine.modelReady ? "checkmark.circle.fill" : "arrow.down.circle")
                        .font(.footnote)
                        .foregroundStyle(engine.modelReady ? .green : .secondary)
                }

                Section("Set up the keyboard (one time)") {
                    Text("1. Settings → General → Keyboard → Keyboards → Add New Keyboard → **Dictate**")
                    Text("2. Tap **Dictate** → turn on **Allow Full Access** (needed to talk to this app)")
                    Text("3. In WhatsApp, hold 🌐 on the keyboard → choose **Dictate** → tap the mic")
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                }
                .font(.callout)

                Section {
                    DisclosureGroup("Diagnostics") {
                        if engine.log.isEmpty {
                            Text("No events yet.").foregroundStyle(.secondary)
                        }
                        ForEach(Array(engine.log.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption.monospaced())
                        }
                    }
                }

                if !engine.history.isEmpty {
                    Section("History") {
                        ForEach(engine.history, id: \.self) { item in
                            Text(item).lineLimit(3)
                                .onTapGesture { UIPasteboard.general.string = item }
                        }
                        Button("Clear history", role: .destructive) { engine.clearHistory() }
                    }
                }
            }
            .navigationTitle("Dictate")
        }
    }

    private var statusLine: String {
        if !engine.modelReady { return "Preparing model…" }
        switch engine.phase {
        case .idle: return engine.sessionActive ? "Ready · keyboard active in all apps" : "Tap to dictate"
        case .recording: return "Listening… tap to finish"
        case .transcribing: return "Transcribing on device…"
        }
    }
}

struct MicButton: View {
    let phase: DictationEngine.Phase
    let level: Float
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill((phase == .recording ? Color.red : Color.accentColor).opacity(0.25))
                    .frame(width: 150, height: 150)
                    .scaleEffect(phase == .recording ? 1 + CGFloat(min(level * 8, 0.5)) : 1)
                    .animation(.easeOut(duration: 0.1), value: level)
                Circle()
                    .fill(phase == .recording ? Color.red : Color.accentColor)
                    .frame(width: 110, height: 110)
                if phase == .transcribing {
                    ProgressView().tint(.white).scaleEffect(1.6)
                } else {
                    Image(systemName: phase == .recording ? "stop.fill" : "mic.fill")
                        .font(.system(size: 42, weight: .semibold)).foregroundStyle(.white)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(!enabled || phase == .transcribing)
        .opacity(enabled ? 1 : 0.5)
        .padding(.vertical, 8)
        .accessibilityLabel(phase == .recording ? "Stop dictation" : "Start dictation")
    }
}
