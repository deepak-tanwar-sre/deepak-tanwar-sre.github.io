import AppKit
import SwiftUI

/// The small pill at the bottom of the screen while you dictate (listening → transcribing).
/// It's a non-activating panel, so it never steals focus from the app you're typing into.
@MainActor
final class Overlay {
    static let shared = Overlay()
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?
    private let model = OverlayModel()

    func show() {
        hideWork?.cancel()
        model.message = nil
        present()
    }

    func hide() {
        hideWork?.cancel()
        panel?.orderOut(nil)
    }

    /// Shows a short message (an error or a tip) for a few seconds.
    func flash(_ text: String) {
        model.message = text
        present()
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.hide() }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: work)
    }

    private func present() {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: f.midX - panel.frame.width / 2, y: f.minY + 24))
        }
        panel.orderFrontRegardless()
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 48),
                            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = NSHostingView(rootView: OverlayView(model: model, engine: .shared))
        return panel
    }
}

@MainActor
final class OverlayModel: ObservableObject {
    @Published var message: String?
}

private struct OverlayView: View {
    @ObservedObject var model: OverlayModel
    @ObservedObject var engine: MacEngine

    var body: some View {
        HStack(spacing: 10) {
            if let message = model.message {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.yellow)
                Text(message).font(.callout).lineLimit(2)
            } else if engine.phase == .transcribing {
                ProgressView().controlSize(.small)
                Text("Transcribing…").font(.callout)
            } else {
                Circle().fill(.red).frame(width: 8, height: 8)
                LevelBars(level: engine.level)
                Text("Listening · Esc to cancel").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 40)
        .background(.regularMaterial, in: Capsule())
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct LevelBars: View {
    let level: Float
    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<7, id: \.self) { i in
                let shape = [0.5, 0.8, 1.0, 0.9, 1.0, 0.8, 0.5][i]
                let height = 4 + CGFloat(min(1, level * 12)) * 18 * shape
                Capsule().fill(.primary).frame(width: 3, height: height)
            }
        }
        .frame(height: 22)
        .animation(.easeOut(duration: 0.08), value: level)
    }
}
