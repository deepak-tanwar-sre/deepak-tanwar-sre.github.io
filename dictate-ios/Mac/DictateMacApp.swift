import SwiftUI

/// Menu-bar app (no Dock icon): hold the hotkey anywhere, speak, release → text is typed where your cursor is.
@main
struct DictateMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var engine = MacEngine.shared

    var body: some Scene {
        MenuBarExtra {
            MenuContent(engine: engine)
        } label: {
            Image(systemName: engine.phase == .recording ? "mic.fill"
                  : engine.phase == .transcribing ? "waveform" : "mic")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            let engine = MacEngine.shared
            // Menu-bar icons can hide behind the MacBook notch, so never leave the user guessing:
            // open Settings until setup is complete, otherwise show a short "running" hint.
            engine.addLog("Launched · set up: \(engine.isSetUp)")
            NSApp.setActivationPolicy(engine.showDockIcon ? .regular : .accessory)
            if !engine.isSetUp {
                SettingsWindow.shared.show()
            } else {
                Overlay.shared.flash("Dictate is running · hold \(engine.hotkey.label) to talk")
            }
        }
    }

    /// Opening the app again (Finder, Spotlight, Launchpad) while it's running shows Settings.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated { SettingsWindow.shared.show() }
        return true
    }
}

/// The Settings window, managed directly with AppKit so it opens reliably from a menu-bar-only app.
/// While it's open Dictate shows a Dock icon (and appears in ⌘Tab), so it's clearly "open";
/// closing the window returns it to a menu-bar-only app that keeps listening for the hotkey.
@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    static let shared = SettingsWindow()
    private var window: NSWindow?

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 680),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.title = "Dictate"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: SettingsView(engine: .shared).frame(minWidth: 520, minHeight: 600))
            w.delegate = self
            w.center()
            window = w
        }
        NSApp.setActivationPolicy(.regular)   // visible in Dock/⌘Tab while Settings is open
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()   // macOS 14+ may refuse plain activation; still bring it to front
        NSApp.activate(ignoringOtherApps: true)
        MacEngine.shared.addLog("Settings window opened")
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated {
            if !MacEngine.shared.showDockIcon { NSApp.setActivationPolicy(.accessory) }
        }
    }
}

private struct MenuContent: View {
    @ObservedObject var engine: MacEngine

    var body: some View {
        Text(status)
        Button(engine.phase == .recording ? "Stop dictation" : "Start dictation") { engine.toggle() }
        Divider()
        if !engine.lastText.isEmpty {
            Button("Copy last: \(engine.lastText.prefix(40))") { Paster.copy(engine.lastText) }
        }
        Button("Settings…") { SettingsWindow.shared.show() }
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
