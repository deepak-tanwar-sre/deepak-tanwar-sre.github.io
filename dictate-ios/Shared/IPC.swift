import Foundation
import UIKit

/// How the keyboard and the main app talk to each other.
///
/// - Commands/events: Darwin notifications (system-wide, no payload, no special entitlement).
/// - Data (state + transcript): a *named* pasteboard. Named pasteboards are shared only between apps
///   from the same developer team, and need no App Group, so this works with a free Apple ID.
enum DictateIPC {
    static let start = "com.dictate.ipc.start"     // keyboard -> app: start recording
    static let stop = "com.dictate.ipc.stop"       // keyboard -> app: stop + transcribe
    static let cancel = "com.dictate.ipc.cancel"   // keyboard -> app: discard recording
    static let ping = "com.dictate.ipc.ping"       // keyboard -> app: are you running?
    static let pong = "com.dictate.ipc.pong"       // app -> keyboard: yes, session is active
    static let state = "com.dictate.ipc.state"     // app -> keyboard: phase changed
    static let result = "com.dictate.ipc.result"   // app -> keyboard: new transcript ready

    static let urlScheme = "dictate"

    static func post(_ name: String) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(name as CFString), nil, nil, true)
    }
}

/// Snapshot the app shares with the keyboard.
struct SharedPayload: Codable {
    var phase: String = "idle"          // idle | recording | transcribing
    var sessionActive: Bool = false
    var resultId: String = ""           // changes every time a new transcript is produced
    var text: String = ""
    var error: String?
    var updatedAt: Double = Date().timeIntervalSince1970   // heartbeat (every 2 s while a session runs)
    var phaseChangedAt: Double? = nil                       // when `phase` last changed
}

@MainActor
enum SharedStore {
    private static let type = "com.dictate.payload"
    private static var board: UIPasteboard? {
        UIPasteboard(name: UIPasteboard.Name("com.dictate.shared"), create: true)
    }

    static func write(_ payload: SharedPayload) {
        guard let data = try? JSONEncoder().encode(payload) else { return }
        board?.setData(data, forPasteboardType: type)
    }

    static func read() -> SharedPayload? {
        guard let data = board?.data(forPasteboardType: type) else { return nil }
        return try? JSONDecoder().decode(SharedPayload.self, from: data)
    }

    /// True if the app wrote its heartbeat recently, i.e. it's running in the background right now.
    static func appIsAlive(maxAge: TimeInterval = 6) -> Bool {
        guard let p = read(), p.sessionActive else { return false }
        return Date().timeIntervalSince1970 - p.updatedAt < maxAge
    }

    // Text before the cursor, sent by the keyboard so the AI cleanup understands the conversation.
    // Separate pasteboard: writing to a pasteboard replaces everything on it.
    private static var contextBoard: UIPasteboard? {
        UIPasteboard(name: UIPasteboard.Name("com.dictate.context"), create: true)
    }
    static func writeContext(_ text: String) {
        contextBoard?.setData(Data(String(text.suffix(400)).utf8), forPasteboardType: "public.utf8-plain-text")
    }
    /// The keyboard confirms which result it typed, so the app can log "typed ✓".
    private static var ackBoard: UIPasteboard? {
        UIPasteboard(name: UIPasteboard.Name("com.dictate.ack"), create: true)
    }
    static func writeAck(_ resultId: String) {
        ackBoard?.setData(Data(resultId.utf8), forPasteboardType: "public.utf8-plain-text")
    }
    static func readAck() -> String {
        guard let d = ackBoard?.data(forPasteboardType: "public.utf8-plain-text") else { return "" }
        return String(decoding: d, as: UTF8.self)
    }

    static func readContext() -> String {
        guard let d = contextBoard?.data(forPasteboardType: "public.utf8-plain-text") else { return "" }
        return String(decoding: d, as: UTF8.self)
    }
}

/// Swift-friendly wrapper around Darwin notification observers (handlers run on the main thread).
@MainActor
final class DarwinObserver {
    static let shared = DarwinObserver()
    private var handlers: [String: () -> Void] = [:]

    fileprivate func fire(_ name: String) { handlers[name]?() }

    func observe(_ name: String, _ handler: @escaping () -> Void) {
        let alreadyRegistered = handlers[name] != nil
        handlers[name] = handler   // replace the handler (e.g. a recreated keyboard view controller)
        guard !alreadyRegistered else { return }
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), observer, darwinCallback,
            name as CFString, nil, .deliverImmediately)
    }
}

/// C callback for Darwin notifications. Declared at file level so it is not actor-isolated.
private let darwinCallback: CFNotificationCallback = { _, observer, name, _, _ in
    guard let observer, let name else { return }
    let key = name.rawValue as String
    let me = Unmanaged<DarwinObserver>.fromOpaque(observer).takeUnretainedValue()
    DispatchQueue.main.async {
        MainActor.assumeIsolated { me.fire(key) }
    }
}
