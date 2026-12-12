import SwiftUI

/// Menu-bar app (no Dock icon): hold the hotkey anywhere, speak, release → text is typed where your cursor is.
@main
struct DictateMacApp: App {
    @StateObject private var engine = MacEngine.shared

    var body: some Scene {
        MenuBarExtra {
            MenuContent(engine: engine)
        } label: {
            Image(systemName: engine.phase == .recording ? "mic.fill"
                  : engine.phase == .transcribing ? "waveform" : "mic")
        }

        Window("Dictate", id: "settings") {
            SettingsView(engine: engine)
                .frame(minWidth: 520, minHeight: 600)
        }
        .windowResizability(.contentSize)
    }
}

private struct MenuContent: View {
    @ObservedObject var engine: MacEngine
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(status)
        Button(engine.phase == .recording ? "Stop dictation" : "Start dictation") { engine.toggle() }
        Divider()
        if !engine.lastText.isEmpty {
            Button("Copy last: \(engine.lastText.prefix(40))") { Paster.copy(engine.lastText) }
        }
        Button("Settings…") {
            openWindow(id: "settings")
            NSApp.activate(ignoringOtherApps: true)
        }
        .keyboardShortcut(",")
        Divider()
        Button("Quit Dictate") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }

    private var status: String {
        if !engine.accessibilityOK { return "⚠️ Needs Accessibility permission (open Settings)" }
        switch engine.phase {
        case .recording: return "Listening…"
        case .transcribing: return "Transcribing…"
        case .idle: return "Hold \(engine.hotkey.label) to dictate"
        }
    }
}
