import AppKit

/// Which key you hold to talk. Right-side modifiers are used because on their own they type nothing,
/// so holding one never inserts a character into the app you're dictating into.
enum Hotkey: String, CaseIterable, Identifiable {
    case rightOption, rightCommand, rightControl, fn

    var id: String { rawValue }
    var label: String {
        switch self {
        case .rightOption: return "Right ⌥ Option"
        case .rightCommand: return "Right ⌘ Command"
        case .rightControl: return "Right ⌃ Control"
        case .fn: return "fn (Globe)"
        }
    }
    var keyCode: UInt16 {
        switch self {
        case .rightOption: return 61
        case .rightCommand: return 54
        case .rightControl: return 62
        case .fn: return 63
        }
    }
    /// Device-specific flag bit, so the *right* key is told apart from the left one
    /// (IOKit NX_DEVICERALTKEYMASK etc.; fn uses the public .function flag).
    var flagBit: UInt {
        switch self {
        case .rightOption: return 0x40
        case .rightCommand: return 0x10
        case .rightControl: return 0x2000
        case .fn: return NSEvent.ModifierFlags.function.rawValue
        }
    }
}

/// Watches the hotkey system-wide. Global monitors need Accessibility permission; without it macOS
/// silently delivers nothing, so `start()` is called again once permission is granted.
@MainActor
final class HotkeyMonitor {
    var key: Hotkey = .rightOption
    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?
    var onEscape: (() -> Void)?

    private var monitors: [Any] = []
    private var isDown = false

    func start() {
        stop()
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { event in
            MainActor.assumeIsolated { self.handle(event) }
        }) { monitors.append(global) }
        // Global monitors skip our own windows, so also listen locally (e.g. while Settings is open).
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { event in
            MainActor.assumeIsolated { self.handle(event) }
            return event
        }) { monitors.append(local) }
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        isDown = false
    }

    private func handle(_ event: NSEvent) {
        if event.type == .keyDown {
            if event.keyCode == 53 { onEscape?() }   // Esc cancels
            return
        }
        guard event.keyCode == key.keyCode else { return }
        let down = event.modifierFlags.rawValue & key.flagBit != 0
        guard down != isDown else { return }
        isDown = down
        down ? onPress?() : onRelease?()
    }
}
