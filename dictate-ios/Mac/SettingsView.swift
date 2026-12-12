import SwiftUI

struct SettingsView: View {
    @ObservedObject var engine: MacEngine
    private let refresh = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section("Permissions") {
                permissionRow("Microphone", ok: engine.micOK,
                              hint: "Needed to hear you.", action: Paster.openMicrophoneSettings)
                permissionRow("Accessibility", ok: engine.accessibilityOK,
                              hint: "Needed for the hotkey and to paste into other apps. Turn on Dictate, then come back.",
                              action: Paster.openAccessibilitySettings)
            }

            Section("How to use") {
                Picker("Hotkey", selection: $engine.hotkey) {
                    ForEach(Hotkey.allCases) { Text($0.label).tag($0) }
                }
                Text("Hold the hotkey, speak, release: the text is typed where your cursor is (WhatsApp, Slack, Mail, anything). Tap it once for hands-free; tap again to finish. Esc cancels.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Start/stop sounds", isOn: $engine.playSounds)
                Toggle("Show Dock icon", isOn: $engine.showDockIcon)
                Toggle("Open at login", isOn: $engine.openAtLogin)
            }

            Section("Speech engine") {
                Picker("Service", selection: $engine.provider) {
                    Text("Groq Whisper · fastest").tag("groq")
                    Text("Sarvam AI · best Roman Hinglish").tag("sarvam")
                }
                SecureField("Groq API key (also used for AI edit)", text: $engine.groqKey)
                Text(MacEngine.keyHint(engine.groqKey, service: "groq")).font(.caption).foregroundStyle(.secondary)
                Link("Get a free Groq key → console.groq.com/keys", destination: URL(string: "https://console.groq.com/keys")!)
                    .font(.caption)
                if engine.provider == "sarvam" {
                    SecureField("Sarvam API key", text: $engine.sarvamKey)
                    Text(MacEngine.keyHint(engine.sarvamKey, service: "sarvam")).font(.caption).foregroundStyle(.secondary)
                    Link("Get a Sarvam key → dashboard.sarvam.ai", destination: URL(string: "https://dashboard.sarvam.ai")!)
                        .font(.caption)
                }
                HStack {
                    Button("Test connection") { engine.testConnection() }
                    Text(engine.testResult).font(.caption)
                }
            }

            Section("Language & AI edit") {
                Picker("Language", selection: $engine.language) {
                    Text("Hinglish (Roman letters)").tag("hinglish")
                    Text("Hindi (देवनागरी)").tag("hi")
                    Text("English").tag("en")
                    Text("Punjabi").tag("pa")
                }
                Toggle("AI edit (fix misheard words, punctuation)", isOn: $engine.aiCleanup)
                if engine.aiCleanup {
                    Picker("Edit strength", selection: $engine.polish) {
                        Text("Light").tag(false)
                        Text("Polish").tag(true)
                    }
                    .pickerStyle(.segmented)
                }
                TextField("Custom words (names, terms), comma separated", text: $engine.customWords)
            }

            Section("Last dictation") {
                if let error = engine.lastError { Text(error).foregroundStyle(.red) }
                if !engine.aiStatus.isEmpty { Text(engine.aiStatus).font(.caption) }
                if !engine.lastText.isEmpty {
                    Text(engine.lastText).textSelection(.enabled)
                    if !engine.lastRaw.isEmpty, engine.lastRaw != engine.lastText {
                        Text("Heard: \(engine.lastRaw)").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                DisclosureGroup("History (\(engine.history.count))") {
                    ForEach(Array(engine.history.enumerated()), id: \.offset) { _, line in
                        HStack {
                            Text(line).textSelection(.enabled)
                            Spacer()
                            Button { Paster.copy(line) } label: { Image(systemName: "doc.on.doc") }
                                .buttonStyle(.borderless)
                        }
                    }
                    if !engine.history.isEmpty { Button("Clear history", role: .destructive) { engine.clearHistory() } }
                }
                DisclosureGroup("Diagnostics") {
                    ForEach(Array(engine.log.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { engine.refreshPermissions() }
        .onReceive(refresh) { _ in engine.refreshPermissions() }
    }

    private func permissionRow(_ name: String, ok: Bool, hint: String, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(ok ? .green : .red)
            VStack(alignment: .leading) {
                Text(name)
                if !ok { Text(hint).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            if !ok { Button("Open Settings", action: action) }
        }
    }
}
