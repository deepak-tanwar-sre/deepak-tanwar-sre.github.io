import AppKit
import AVFoundation
import ServiceManagement
import SwiftUI

/// The Mac app's brain: hold the hotkey → record; release → transcribe in the cloud,
/// optionally clean up with AI, then paste into whatever app has focus (like Wispr Flow).
@MainActor
final class MacEngine: ObservableObject {
    static let shared = MacEngine()

    enum Phase: String { case idle, recording, transcribing }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var level: Float = 0
    @Published private(set) var lastText = ""
    @Published private(set) var lastRaw = ""
    @Published private(set) var lastError: String?
    @Published private(set) var history: [String] = UserDefaults.standard.stringArray(forKey: "history") ?? []
    @Published private(set) var log: [String] = UserDefaults.standard.stringArray(forKey: "log") ?? []
    @Published private(set) var testResult = ""
    /// What happened in the AI edit step for the last dictation (shown in Settings).
    @Published private(set) var aiStatus = ""
    @Published private(set) var accessibilityOK = Paster.isTrusted
    @Published private(set) var micOK = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized

    // MARK: Settings (UserDefaults; keys in the Keychain)

    /// "groq" (fast Whisper) · "sarvam" (best Roman Hinglish).
    @Published var provider = UserDefaults.standard.string(forKey: "cloudProvider") ?? "groq" {
        didSet { UserDefaults.standard.set(provider, forKey: "cloudProvider") }
    }
    @Published var groqKey = KeychainStore.load(account: "groq") {
        didSet { KeychainStore.save(Self.cleanKey(groqKey), account: "groq") }
    }
    @Published var sarvamKey = KeychainStore.load(account: "sarvam") {
        didSet { KeychainStore.save(Self.cleanKey(sarvamKey), account: "sarvam") }
    }
    @Published var language = UserDefaults.standard.string(forKey: "language") ?? "hinglish" {
        didSet { UserDefaults.standard.set(language, forKey: "language") }
    }
    @Published var customWords = UserDefaults.standard.string(forKey: "customWords") ?? "" {
        didSet { UserDefaults.standard.set(customWords, forKey: "customWords") }
    }
    @Published var aiCleanup = UserDefaults.standard.object(forKey: "aiCleanup") as? Bool ?? true {
        didSet { UserDefaults.standard.set(aiCleanup, forKey: "aiCleanup") }
    }
    @Published var polish = UserDefaults.standard.bool(forKey: "polish") {
        didSet { UserDefaults.standard.set(polish, forKey: "polish") }
    }
    @Published var hotkey = Hotkey(rawValue: UserDefaults.standard.string(forKey: "hotkey") ?? "") ?? .rightOption {
        didSet { UserDefaults.standard.set(hotkey.rawValue, forKey: "hotkey"); hotkeys.key = hotkey }
    }
    /// Dock icon on (default): clicking Dictate in the Dock/Finder always opens Settings.
    @Published var showDockIcon = UserDefaults.standard.object(forKey: "showDockIcon") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(showDockIcon, forKey: "showDockIcon")
            NSApp.setActivationPolicy(showDockIcon ? .regular : .accessory)
        }
    }
    /// Start Dictate automatically when you log in (macOS Login Items).
    @Published var openAtLogin = SMAppService.mainApp.status == .enabled {
        didSet {
            guard openAtLogin != (SMAppService.mainApp.status == .enabled) else { return }
            do {
                if openAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                addLog("Open at login: \(openAtLogin ? "on" : "off")")
            } catch {
                addLog("Open at login failed: \(error.localizedDescription) (install to /Applications with ./install-mac.sh)")
                openAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
    }
    @Published var playSounds = UserDefaults.standard.object(forKey: "sounds") as? Bool ?? true {
        didSet { UserDefaults.standard.set(playSounds, forKey: "sounds") }
    }

    private let recorder = AudioRecorder()
    private let hotkeys = HotkeyMonitor()
    private var recordingStartedAt = Date()
    private var job: Task<Void, Never>?
    private var levelThrottle = Date.distantPast

    private init() {
        recorder.onLog = { [weak self] in self?.addLog($0) }
        recorder.onLevel = { level in
            Task { @MainActor in MacEngine.shared.updateLevel(level) }
        }
        recorder.onStoppedUnexpectedly = { [weak self] in
            self?.addLog("Mic stopped unexpectedly")
            self?.cancel()
        }
        hotkeys.key = hotkey
        hotkeys.onPress = { [weak self] in self?.hotkeyDown() }
        hotkeys.onRelease = { [weak self] in self?.hotkeyUp() }
        hotkeys.onEscape = { [weak self] in self?.cancel() }
        hotkeys.start()
        addLog("App launched · hotkey \(hotkey.label)")
        if !Paster.isTrusted {
            Paster.askForAccessibility()
            // Notice when the user flips the switch in System Settings, without needing a relaunch.
            Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { timer in
                MainActor.assumeIsolated {
                    MacEngine.shared.refreshPermissions()
                    if MacEngine.shared.accessibilityOK { timer.invalidate() }
                }
            }
        }
        requestMic()
    }

    /// Mic + Accessibility allowed and a key for the chosen service entered.
    var isSetUp: Bool {
        micOK && Paster.isTrusted && !(provider == "groq" ? Self.cleanKey(groqKey) : Self.cleanKey(sarvamKey)).isEmpty
    }

    /// Removes what often sneaks in when pasting a key: spaces/newlines anywhere, quotes, "Bearer ".
    static func cleanKey(_ raw: String) -> String {
        var k = raw.components(separatedBy: .whitespacesAndNewlines).joined()
        k = k.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`“”‘’"))
        if k.lowercased().hasPrefix("bearer") { k = String(k.dropFirst(6)) }
        return k
    }

    /// Shown under the key field so you can check the right key was saved, without revealing it.
    static func keyHint(_ raw: String, service: String) -> String {
        let k = cleanKey(raw)
        guard !k.isEmpty else { return "No key saved" }
        let masked = "\(k.prefix(4))…\(k.suffix(4)) · \(k.count) characters"
        if service == "groq", !k.hasPrefix("gsk_") {
            return "⚠️ \(masked). Groq keys start with gsk_ — this looks like a different key."
        }
        return "Saved: \(masked)"
    }

    private func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    func refreshPermissions() {
        let trusted = Paster.isTrusted
        // Monitors created before permission was granted receive nothing: recreate them once.
        if trusted && !accessibilityOK { hotkeys.start(); addLog("Accessibility granted ✓") }
        accessibilityOK = trusted
        micOK = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    func requestMic() {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            Task { @MainActor in
                MacEngine.shared.micOK = granted
                if !granted { MacEngine.shared.addLog("Microphone permission denied") }
            }
        }
    }

    // MARK: Hotkey: hold to talk; a quick tap starts hands-free mode (tap again to stop).

    private var handsFree = false

    private func hotkeyDown() {
        switch phase {
        case .idle: startRecording()
        case .recording where handsFree: handsFree = false; stopRecording()
        default: break
        }
    }

    private func hotkeyUp() {
        guard phase == .recording, !handsFree else { return }
        if Date().timeIntervalSince(recordingStartedAt) < 0.35 {
            handsFree = true   // quick tap → keep listening until the next tap
            addLog("Hands-free: tap \(hotkey.label) again to finish, Esc to cancel")
        } else {
            stopRecording()
        }
    }

    // MARK: Recording

    func toggle() { phase == .recording ? stopRecording() : startRecording() }

    func startRecording() {
        guard phase == .idle else { return }
        guard micOK else { lastError = "Allow microphone access (System Settings → Privacy & Security → Microphone)"; requestMic(); return }
        guard !(provider == "groq" ? Self.cleanKey(groqKey) : Self.cleanKey(sarvamKey)).isEmpty else {
            lastError = "Add your \(provider == "groq" ? "Groq" : "Sarvam") API key in Settings."
            Overlay.shared.flash(lastError!)
            return
        }
        do {
            recorder.beginCapture()
            try recorder.start()
            recordingStartedAt = Date()
            phase = .recording
            lastError = nil
            handsFree = false
            if playSounds { NSSound(named: "Tink")?.play() }
            Overlay.shared.show()
        } catch {
            lastError = "Mic error: \(error.localizedDescription)"
            addLog(lastError!)
        }
    }

    func stopRecording() {
        guard phase == .recording else { return }
        let audio = recorder.endCapture()
        recorder.stop()   // releases the mic, so macOS's orange mic dot goes away
        phase = .transcribing
        if playSounds { NSSound(named: "Pop")?.play() }
        job = Task { await transcribe(audio) }
    }

    func cancel() {
        job?.cancel()
        if phase == .recording { _ = recorder.endCapture(); recorder.stop() }
        handsFree = false
        phase = .idle
        Overlay.shared.hide()
    }

    private func updateLevel(_ value: Float) {
        guard Date().timeIntervalSince(levelThrottle) > 0.05 else { return }
        levelThrottle = Date()
        level = value
    }

    // MARK: Transcription

    private func transcribe(_ audio: [Float]) async {
        let started = Date()
        let clip = Self.trimSilence(audio)
        addLog(String(format: "Sending %.1fs of speech (recorded %.1fs)", Double(clip.count) / 16_000, Double(audio.count) / 16_000))
        guard clip.count > 16_000 / 4 else { return finish(text: "", error: "Didn't hear any speech.") }
        do {
            var text: String
            var englishPass = ""
            if provider == "sarvam" {
                text = try await SarvamTranscriber.transcribe(clip, language: language, apiKey: Self.cleanKey(sarvamKey))
                addLog("Sarvam: \(SarvamTranscriber.lastInfo)")
            } else {
                let hinglish = language == "hinglish"
                let words = trim(customWords).isEmpty ? "" : " \(trim(customWords))."
                if hinglish && aiCleanup {
                    // Mixed Hindi + English: listen twice (Hindi mode + English mode) in parallel and let
                    // the AI merge them, so English words in a Hindi sentence aren't garbled.
                    let both = try await GroqTranscriber.transcribeHinglish(clip, prompt: Self.hindiPrompt + words,
                                                                            apiKey: Self.cleanKey(groqKey))
                    text = both.hindi
                    englishPass = Self.clean(both.english)
                    addLog("Groq dual pass · hi: \(text.prefix(50)) · en: \(englishPass.prefix(50))")
                } else {
                    let prompt = (hinglish ? Self.hinglishPrompt : language == "hi" ? Self.hindiPrompt : "") + words
                    text = try await GroqTranscriber.transcribe(clip, language: hinglish ? "hi" : language,
                                                                prompt: prompt, apiKey: Self.cleanKey(groqKey))
                    addLog("Groq: \(GroqTranscriber.lastInfo)")
                }
            }
            text = Self.clean(text)
            lastRaw = englishPass.isEmpty ? text : "\(text)  |  \(englishPass)"
            if Task.isCancelled { return }
            if !text.isEmpty, aiCleanup {
                if Self.cleanKey(groqKey).isEmpty {
                    aiStatus = "AI edit skipped: add your Groq key in Settings"
                } else {
                    do {
                        let cleaned = try await GroqTranscriber.cleanUp(raw: text, language: language, customWords: customWords,
                                                                        context: "", polish: polish,
                                                                        englishPass: englishPass, apiKey: Self.cleanKey(groqKey))
                        aiStatus = "✅ " + GroqTranscriber.lastInfo
                        text = cleaned
                    } catch {
                        aiStatus = "❌ AI edit failed: \(friendly(error))"
                    }
                }
                addLog(aiStatus)
            } else if !aiCleanup {
                aiStatus = "AI edit is off"
            }
            if language == "hinglish", GroqTranscriber.containsDevanagari(text) {
                text = await GroqTranscriber.ensureRoman(text, apiKey: Self.cleanKey(groqKey))
                addLog("Converted Devanagari to Roman Hinglish")
            }
            if Task.isCancelled { return }
            addLog(String(format: "Done in %.1fs", Date().timeIntervalSince(started)))
            finish(text: text, error: text.isEmpty ? "No speech detected." : nil)
        } catch {
            if Task.isCancelled { return }
            addLog("Cloud failed: \(error.localizedDescription)")
            finish(text: "", error: friendly(error))
        }
    }

    private func finish(text: String, error: String?) {
        phase = .idle
        lastError = error
        if let error { Overlay.shared.flash(error) } else { Overlay.shared.hide() }
        guard !text.isEmpty else { return }
        lastText = text
        history.insert(text, at: 0)
        history = Array(history.prefix(50))
        UserDefaults.standard.set(history, forKey: "history")
        if Paster.isTrusted {
            Paster.paste(text)
        } else {
            Paster.copy(text)
            Overlay.shared.flash("Copied. Allow Accessibility so Dictate can paste for you.")
        }
    }

    func clearHistory() { history = []; UserDefaults.standard.removeObject(forKey: "history") }

    func addLog(_ line: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        log.insert("\(f.string(from: Date()))  \(line)", at: 0)
        log = Array(log.prefix(80))
        UserDefaults.standard.set(log, forKey: "log")
    }

    func testConnection() {
        testResult = "Testing…"
        Task {
            do {
                if provider == "sarvam" {
                    let t = Date()
                    _ = try await SarvamTranscriber.transcribe([Float](repeating: 0.0005, count: 8_000),
                                                               language: language, apiKey: Self.cleanKey(sarvamKey))
                    testResult = String(format: "✅ Sarvam connected in %.1fs", Date().timeIntervalSince(t))
                } else {
                    let s = try await GroqTranscriber.testConnection(apiKey: Self.cleanKey(groqKey))
                    testResult = String(format: "✅ Groq connected in %.1fs", s)
                }
            } catch {
                testResult = "❌ " + friendly(error)
            }
        }
    }

    // MARK: Helpers (same logic as the iPhone app)

    static let hindiPrompt = "नमस्ते, आप कैसे हैं? मेरा नाम दीपक है। मुझे नहीं पता क्या हुआ।"

    static let hinglishPrompt =
        "Haan bhai, main theek hoon. Aap kaise ho? Mera naam Deepak hai. Mujhe nahi pata kya hua. " +
        "Kal office mein meeting hai, toh please time pe aa jana. Okay, chalo baad mein baat karte hain."

    /// Cuts leading/trailing silence so less audio is uploaded (faster, fewer hallucinations).
    static func trimSilence(_ a: [Float]) -> [Float] {
        let frame = 320   // 20 ms at 16 kHz
        guard a.count > frame * 4 else { return a }
        var energies: [Float] = []
        energies.reserveCapacity(a.count / frame)
        var i = 0
        while i + frame <= a.count {
            var sum: Float = 0
            for j in i..<(i + frame) { sum += a[j] * a[j] }
            energies.append(sqrt(sum / Float(frame)))
            i += frame
        }
        let peak = energies.max() ?? 0
        let threshold = max(0.004, peak * 0.06)
        guard let first = energies.firstIndex(where: { $0 > threshold }),
              let last = energies.lastIndex(where: { $0 > threshold }) else { return [] }
        let pad = 15   // frames = 0.3 s
        return Array(a[(max(0, first - pad) * frame)..<min(a.count, (last + 1 + pad) * frame)])
    }

    static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: #"\[[^\]]*\]|\((music|silence|noise|inaudible)\)"#, with: "",
                               options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func friendly(_ error: Error) -> String {
        let service = provider == "sarvam" ? "Sarvam" : "Groq"
        if let u = error as? URLError {
            switch u.code {
            case .timedOut: return "\(u.failingURL?.host ?? service) didn't answer in time."
            case .notConnectedToInternet, .networkConnectionLost: return "No internet connection."
            default: return "Network problem: \(u.localizedDescription)"
            }
        }
        if case CloudTranscriber.CloudError.http(let code, let message) = error {
            switch code {
            case 401, 403:
                return "\(service) rejected the key (\(code): \(message.prefix(80))). Create a new key and paste it in Settings → \(service) API key."
            case 429: return "\(service) free limit reached for now. Wait a minute."
            default: return "\(service) error \(code): \(message.prefix(120))"
            }
        }
        return error.localizedDescription
    }
}
