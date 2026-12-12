import AVFoundation
import CoreML
import SwiftUI
import WhisperKit

/// The brain of the app: loads Whisper, keeps the background "Flow session" alive,
/// records on request (from this app or from the keyboard), transcribes on-device,
/// and hands the text to the keyboard.
@MainActor
final class DictationEngine: ObservableObject {
    static let shared = DictationEngine()

    enum Phase: String { case idle, recording, transcribing }

    static let models: [(id: String, label: String)] = [
        ("openai_whisper-tiny.en", "Tiny · English · fastest"),
        ("openai_whisper-base.en", "Base · English · recommended"),
        ("openai_whisper-small.en", "Small · English · most accurate"),
        ("openai_whisper-base", "Base · Multilingual · fast, weak Hindi"),
        ("openai_whisper-small", "Small · Multilingual · best for Hindi/Hinglish"),
    ]

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var sessionActive = false
    @Published private(set) var modelReady = false
    @Published private(set) var modelStatus = "Not loaded"
    @Published private(set) var level: Float = 0
    @Published private(set) var lastText = ""
    @Published private(set) var lastError: String?
    @Published var showReturnHint = false
    @Published private(set) var history: [String] = UserDefaults.standard.stringArray(forKey: "history") ?? []

    @Published var modelName = UserDefaults.standard.string(forKey: "model") ?? "openai_whisper-base.en" {
        didSet { UserDefaults.standard.set(modelName, forKey: "model"); if !isCloud { loadModel() } }
    }
    /// "hinglish" = Hindi/English mix written in Roman letters ("Mera naam kya hai").
    @Published var language = UserDefaults.standard.string(forKey: "language") ?? "en" {
        didSet { UserDefaults.standard.set(language, forKey: "language"); if isCloud { applyEngine() } }
    }
    /// Names and words Whisper should spell your way (e.g. "Deepak, Tanwar, Gurgaon").
    @Published var customWords = UserDefaults.standard.string(forKey: "customWords") ?? "" {
        didSet { UserDefaults.standard.set(customWords, forKey: "customWords") }
    }
    /// Recent session events, shown under Diagnostics. Persisted, so it survives iOS killing the app.
    @Published private(set) var log: [String] = UserDefaults.standard.stringArray(forKey: "log") ?? []

    /// "cloud" = Gemini (best Hindi/Hinglish, needs internet) · "offline" = Whisper on the iPhone.
    @Published var engineMode = UserDefaults.standard.string(forKey: "engine") ?? "offline" {
        didSet { UserDefaults.standard.set(engineMode, forKey: "engine"); applyEngine() }
    }
    @Published var apiKey = KeychainStore.load(account: "gemini") {
        didSet { KeychainStore.save(apiKey.trimmingCharacters(in: .whitespacesAndNewlines), account: "gemini"); applyEngine() }
    }
    @Published var cloudModel = UserDefaults.standard.string(forKey: "cloudModel") ?? CloudTranscriber.defaultModel {
        didSet { UserDefaults.standard.set(cloudModel, forKey: "cloudModel") }
    }
    var isCloud: Bool { engineMode == "cloud" }
    /// "groq" = Whisper Large-v3 on Groq (fast) · "gemini" = Gemini audio (slow on the free tier).
    @Published var cloudProvider = UserDefaults.standard.string(forKey: "cloudProvider") ?? "groq" {
        didSet { UserDefaults.standard.set(cloudProvider, forKey: "cloudProvider"); applyEngine() }
    }
    @Published var sarvamKey = KeychainStore.load(account: "sarvam") {
        didSet { KeychainStore.save(sarvamKey.trimmingCharacters(in: .whitespacesAndNewlines), account: "sarvam"); applyEngine() }
    }
    private var sarvamKeyTrimmed: String { sarvamKey.trimmingCharacters(in: .whitespacesAndNewlines) }
    @Published var groqKey = KeychainStore.load(account: "groq") {
        didSet { KeychainStore.save(groqKey.trimmingCharacters(in: .whitespacesAndNewlines), account: "groq"); applyEngine() }
    }
    /// AI cleanup after transcription (fix misheard words, fillers, punctuation, Hinglish style).
    @Published var aiCleanup = UserDefaults.standard.object(forKey: "aiCleanup") as? Bool ?? true {
        didSet { UserDefaults.standard.set(aiCleanup, forKey: "aiCleanup") }
    }
    /// "AI edit" strength: false = Light (fix errors only), true = Polish (also smooth grammar).
    @Published var polish = UserDefaults.standard.bool(forKey: "polish") {
        didSet { UserDefaults.standard.set(polish, forKey: "polish") }
    }
    /// What the speech model heard before AI cleanup (shown as "Heard: …" in the app).
    @Published private(set) var lastRaw = ""
    private var heartbeatTimer: Timer?
    private var server: LocalServer?
    /// Keyboard requests waiting for the transcript (`/stop` is answered when transcription ends).
    private var stopWaiters: [CheckedContinuation<LocalLink.Reply, Never>] = []
    private var lastReply = LocalLink.Reply()
    /// Text before the cursor in the other app, sent by the keyboard with `/start`.
    private var linkContext = ""
    private var geminiKey: String { apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var groqKeyTrimmed: String { groqKey.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Minutes the background session stays alive after the last dictation (0 = until you stop it).
    @Published var sessionMinutes = UserDefaults.standard.object(forKey: "sessionMinutes") as? Int ?? 15 {
        didSet { UserDefaults.standard.set(sessionMinutes, forKey: "sessionMinutes"); resetIdleTimer() }
    }

    private let recorder = AudioRecorder()
    private var whisper: WhisperKit?
    private var loadedModel = ""
    private var loadingModel = ""
    private var idleTimer: Timer?
    private var maxTimer: Timer?
    private let maxSeconds: TimeInterval = 300

    private init() {
        recorder.onLevel = { [weak self] value in
            Task { @MainActor in self?.level = value }
        }
        recorder.onStoppedUnexpectedly = { [weak self] in
            self?.addLog("Mic could not restart: session ended")
            self?.endSession()
        }
        recorder.onLog = { [weak self] in self?.addLog($0) }

        let darwin = DarwinObserver.shared
        darwin.observe(DictateIPC.start) { [weak self] in
            self?.addLog("Keyboard: start")
            self?.startRecording()
        }
        darwin.observe(DictateIPC.stop) { [weak self] in
            self?.addLog("Keyboard: stop")
            self?.stopRecording()
        }
        darwin.observe(DictateIPC.cancel) { [weak self] in self?.cancelRecording() }
        darwin.observe(DictateIPC.ping) { [weak self] in
            guard let self else { return }
            self.addLog(self.sessionActive ? "Keyboard ping → answered" : "Keyboard ping → no session")
            if self.sessionActive { DictateIPC.post(DictateIPC.pong) }
        }

        // Calls, Siri or another app's recording interrupt the mic. Pause, then resume when it ends
        // (instead of ending the session, which would force the keyboard to reopen the app).
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            MainActor.assumeIsolated { self?.handleInterruption(type) }
        }
        nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.addLog("iOS audio services reset: restarting mic")
                self?.recorder.restart()
            }
        }
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.addLog(self.sessionActive ? "App in background · mic session alive" : "App in background · no session")
            }
        }

        addLog("App launched")   // seeing this after a background period means iOS had killed the app
        server = LocalServer(log: { [weak self] in self?.addLog($0) }) { [weak self] path, query in
            await self?.handleLink(path, query) ?? LocalLink.Reply(ok: false)
        }
        server?.start()
        publish()
        applyEngine()
    }

    /// Switch between cloud and on-device engines. Cloud mode frees the Whisper model's memory so
    /// iOS is far less likely to kill the app in the background.
    func applyEngine() {
        if isCloud {
            whisper = nil
            loadedModel = ""
            loadingModel = ""
            let groq = cloudProvider == "groq"
            let key = cloudProvider == "sarvam" ? sarvamKeyTrimmed : (groq ? groqKeyTrimmed : geminiKey)
            let hasKey = !key.isEmpty
            modelReady = hasKey
            if cloudProvider == "sarvam" {
                modelStatus = hasKey ? "Ready · Sarvam (made for Hindi/Hinglish) · needs internet" : "Paste your Sarvam API key below"
            } else if !hasKey {
                modelStatus = groq ? "Paste your free Groq API key below" : "Paste your free Gemini API key below"
            } else if groq && language == "hinglish" && geminiKey.isEmpty {
                modelStatus = "Ready · Groq. Add a Gemini key too for Roman Hinglish (else Devanagari)"
            } else {
                modelStatus = groq ? "Ready · Cloud (Groq Whisper Large) · needs internet" : "Ready · Cloud (Gemini) · needs internet"
            }
        } else {
            loadModel()
        }
    }

    private func handleInterruption(_ type: AVAudioSession.InterruptionType) {
        guard sessionActive else { return }
        if type == .began {
            addLog("Mic interrupted (call/Siri/another app)")
            if phase == .recording {
                maxTimer?.invalidate()
                _ = recorder.endCapture()
                finish(text: "", error: "Recording was interrupted. Try again.")
            }
        } else {
            addLog("Interruption ended: resuming mic")
            recorder.restart()
        }
    }

    func addLog(_ line: String) {
        let time = Date().formatted(date: .omitted, time: .standard)
        log.insert("\(time)  \(line)", at: 0)
        if log.count > 40 { log.removeLast(log.count - 40) }
        UserDefaults.standard.set(log, forKey: "log")
    }

    // MARK: Model

    func loadModel() {
        let name = modelName
        guard !isCloud, loadedModel != name, loadingModel != name else { return }
        loadingModel = name
        modelReady = false
        modelStatus = "Downloading & optimizing model… first time takes 1–5 min. Keep the app open."
        Task {
            do {
                // CPU + Neural Engine only: iOS forbids GPU work while the app is in the background.
                let compute = ModelComputeOptions(melCompute: .cpuOnly,
                                                  audioEncoderCompute: .cpuAndNeuralEngine,
                                                  textDecoderCompute: .cpuAndNeuralEngine,
                                                  prefillCompute: .cpuOnly)
                let kit = try await WhisperKit(WhisperKitConfig(model: name, computeOptions: compute, prewarm: true))
                defer { if self.loadingModel == name { self.loadingModel = "" } }
                guard name == self.modelName, !self.isCloud else { return } // settings changed meanwhile
                self.whisper = kit
                self.loadedModel = name
                self.modelReady = true
                self.modelStatus = "Ready · works offline"
            } catch {
                if self.loadingModel == name { self.loadingModel = "" }
                self.modelStatus = "Model failed to load: \(error.localizedDescription). Check internet and retry."
            }
        }
    }

    // MARK: Session (keeps the app alive in the background so the keyboard can use it)

    func startSession() throws {
        try recorder.start()
        sessionActive = true
        addLog("Session started")
        // Heartbeat: the keyboard checks this timestamp to know the app is still running.
        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.heartbeat() }
        }
        resetIdleTimer()
        publish()
    }

    // MARK: Keyboard link (local HTTP)

    private func handleLink(_ path: String, _ query: [String: String]) async -> LocalLink.Reply {
        switch path {
        case "/start":
            linkContext = query["ctx"] ?? ""
            addLog("Keyboard: start")
            startRecording()
            return linkStatus(ok: phase == .recording, error: phase == .recording ? nil : lastError)
        case "/stop":
            addLog("Keyboard: stop")
            if phase == .recording { stopRecording() }
            guard phase == .transcribing else { return linkStatus(ok: false, error: "Not recording") }
            return await withCheckedContinuation { stopWaiters.append($0) }
        case "/cancel":
            cancelRecording()
            return linkStatus()
        case "/last":
            return lastReply
        default:   // "/status"
            return linkStatus()
        }
    }

    private func linkStatus(ok: Bool = true, error: String? = nil) -> LocalLink.Reply {
        var r = LocalLink.Reply()
        r.ok = ok
        r.phase = phase.rawValue
        r.session = sessionActive
        r.ready = modelReady
        r.resultId = lastReply.resultId
        r.error = error
        return r
    }

    private func answerWaiters(_ reply: LocalLink.Reply) {
        let waiters = stopWaiters
        stopWaiters = []
        waiters.forEach { $0.resume(returning: reply) }
    }

    private var lastAckLogged = ""

    private func heartbeat() {
        let ack = SharedStore.readAck()
        if !ack.isEmpty, ack != lastAckLogged {
            lastAckLogged = ack
            addLog("Keyboard typed the text ✓")
        }
        guard sessionActive, var p = SharedStore.read() else { return }
        p.sessionActive = true
        p.updatedAt = Date().timeIntervalSince1970
        SharedStore.write(p)
    }

    func endSession() {
        heartbeatTimer?.invalidate()
        answerWaiters(linkStatus(ok: false, error: "Session ended"))
        if sessionActive { addLog("Session ended") }
        if phase == .recording { _ = recorder.endCapture() }
        recorder.stop()
        sessionActive = false
        phase = .idle
        level = 0
        idleTimer?.invalidate()
        maxTimer?.invalidate()
        publish()
    }

    private func resetIdleTimer() {
        idleTimer?.invalidate()
        guard sessionActive, sessionMinutes > 0 else { return }
        idleTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(sessionMinutes * 60), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                if self?.phase == .idle { self?.endSession() }
            }
        }
    }

    // MARK: Recording

    func toggleRecording() {
        phase == .recording ? stopRecording() : startRecording()
    }

    func startRecording() {
        guard phase == .idle else { return }
        do {
            // Starting the mic only works while the app is in the foreground; afterwards the
            // running session lets the keyboard start/stop recordings from any app.
            if !recorder.isRunning { try startSession() }
        } catch {
            finish(text: "", error: "Microphone unavailable: \(error.localizedDescription)")
            return
        }
        recorder.beginCapture()
        phase = .recording
        lastError = nil
        idleTimer?.invalidate()
        maxTimer?.invalidate()
        maxTimer = Timer.scheduledTimer(withTimeInterval: maxSeconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopRecording() }
        }
        publish()
    }

    func stopRecording() {
        guard phase == .recording else { return }
        maxTimer?.invalidate()
        let audio = recorder.endCapture()
        phase = .transcribing
        level = 0
        publish()
        Task { await transcribe(audio) }
    }

    func cancelRecording() {
        guard phase == .recording else { return }
        answerWaiters(linkStatus(ok: false, error: "Cancelled"))
        maxTimer?.invalidate()
        _ = recorder.endCapture()
        phase = .idle
        resetIdleTimer()
        publish()
    }

    private func transcribe(_ audio: [Float]) async {
        guard audio.count > 16_000 / 2 else { return finish(text: "", error: "Too short. Hold on a bit longer.") }
        if isCloud {
            // Ask iOS for extra time so the request finishes even if the app is about to be suspended.
            let bg = UIApplication.shared.beginBackgroundTask(withName: "transcribe")
            defer { UIApplication.shared.endBackgroundTask(bg) }
            do {
                let started = Date()
                let clip = Self.trimSilence(audio)
                addLog(String(format: "Sending %.1fs of speech (recorded %.1fs, %d KB)",
                              Double(clip.count) / 16_000, Double(audio.count) / 16_000, clip.count * 2 / 1024))
                guard clip.count > 16_000 / 4 else { return finish(text: "", error: "Didn't hear any speech. Speak a bit louder.") }
                let raw: String
                if cloudProvider == "sarvam" {
                    raw = try await transcribeWithSarvam(clip)
                } else if cloudProvider == "groq" {
                    raw = try await transcribeWithGroq(clip)
                } else {
                    raw = try await CloudTranscriber.transcribe(clip, language: language, customWords: customWords,
                                                                model: cloudModel, apiKey: geminiKey)
                    addLog("Gemini: \(CloudTranscriber.lastInfo)")
                }
                let text = Self.clean(raw)
                addLog(String(format: "Cloud transcript in %.1fs total", Date().timeIntervalSince(started)))
                finish(text: text, error: text.isEmpty ? "No speech detected." : nil)
            } catch {
                let detail = (error as? URLError).map { "network error \($0.code.rawValue)" } ?? "api"
                addLog("Cloud failed (\(detail)): \(error.localizedDescription)")
                finish(text: "", error: Self.friendly(error))
            }
            return
        }
        guard let whisper, modelReady else { return finish(text: "", error: "Model is still loading. Open Dictate and wait for Ready.") }
        do {
            let english = modelName.hasSuffix(".en")
            let hinglish = !english && language == "hinglish"
            let lang = english ? "en" : (hinglish ? "hi" : language)
            var options = DecodingOptions(task: .transcribe, language: lang, temperature: 0,
                                          skipSpecialTokens: true, withoutTimestamps: true)
            // Force the chosen language: no auto-detect, and no prefill cache (it can override the
            // language token, which made Hindi come out in Urdu script).
            options.usePrefillPrompt = true
            options.usePrefillCache = false
            options.detectLanguage = false
            // A prompt steers Whisper's spelling and script: Roman-letter Hinglish examples make it
            // write "Mera naam kya hai" instead of Devanagari or an English translation.
            var prompt = hinglish ? Self.hinglishPrompt : (lang == "hi" ? Self.hindiPrompt : "")
            let words = customWords.trimmingCharacters(in: .whitespacesAndNewlines)
            if !words.isEmpty { prompt += " \(words)." }
            if !prompt.isEmpty, let tokenizer = whisper.tokenizer {
                options.promptTokens = tokenizer.encode(text: " " + prompt.trimmingCharacters(in: .whitespaces))
                    .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
                options.usePrefillPrompt = true
            }
            let results = try await whisper.transcribe(audioArray: audio, decodeOptions: options)
            let text = Self.clean(results.map(\.text).joined(separator: " "))
            finish(text: text, error: text.isEmpty ? "No speech detected." : nil)
        } catch {
            finish(text: "", error: error.localizedDescription)
        }
    }

    /// Cut silence at the start and end (keeps 0.3 s padding) so less audio is uploaded.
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
        let start = max(0, first - pad) * frame
        let end = min(a.count, (last + 1 + pad) * frame)
        return Array(a[start..<end])
    }

    /// Plain-language error messages for the most common cloud problems.
    static func friendly(_ error: Error) -> String {
        if let u = error as? URLError {
            switch u.code {
            case .timedOut:
                let host = u.failingURL?.host ?? "the cloud service"
                return "\(host) didn't answer in time. Check internet (try Wi-Fi), then tap Test connection."
            case .notConnectedToInternet, .networkConnectionLost: return "No internet connection."
            default: return "Network problem: \(u.localizedDescription)"
            }
        }
        if case CloudTranscriber.CloudError.http(let code, let msg) = error {
            switch code {
            case 400 where msg.localizedCaseInsensitiveContains("API key"), 401, 403:
                return "API key rejected. Copy it again (Groq: console.groq.com/keys · Gemini: aistudio.google.com/apikey)."
            case 404: return "Model not found. Pick another Cloud model."
            case 429: return "Free limit reached for now. Wait a minute and try again."
            default: break
            }
        }
        return error.localizedDescription
    }

    /// Groq Whisper Large-v3. For Hinglish: transcribe as Hindi (most accurate), then convert to
    /// Roman letters with a fast Gemini text request (if a Gemini key is set).
    private func transcribeWithGroq(_ clip: [Float]) async throws -> String {
        let hinglish = language == "hinglish"
        let lang = hinglish ? "hi" : language
        var prompt = lang == "hi" ? Self.hindiPrompt : ""
        let words = customWords.trimmingCharacters(in: .whitespacesAndNewlines)
        if !words.isEmpty { prompt += " \(words)." }
        // Hinglish + AI cleanup: listen twice (Hindi mode + English mode) and let the AI merge them, so
        // English words in a Hindi sentence ("create a copy") aren't turned into Hindi-sounding nonsense.
        let dualPass = hinglish && aiCleanup
        var englishPass = ""
        let text: String
        if dualPass {
            let both = try await GroqTranscriber.transcribeHinglish(clip, prompt: prompt, apiKey: groqKeyTrimmed)
            text = both.hindi
            englishPass = both.english
            addLog("Groq dual pass · hi: \(text.prefix(50)) · en: \(englishPass.prefix(50))")
        } else {
            text = try await GroqTranscriber.transcribe(clip, language: lang, prompt: prompt, apiKey: groqKeyTrimmed)
        }
        addLog("Groq: \(GroqTranscriber.lastInfo)")
        lastRaw = englishPass.isEmpty ? text : "\(text)  |  \(englishPass)"
        guard !text.isEmpty else { return text }
        if !aiCleanup { addLog("AI cleanup is off (Engine → AI cleanup)") }
        if aiCleanup {
            do {
                let cleaned = try await GroqTranscriber.cleanUp(raw: text, language: language, customWords: customWords,
                                                                context: linkContext.isEmpty ? SharedStore.readContext() : linkContext,
                                                                polish: polish, englishPass: englishPass,
                                                                apiKey: groqKeyTrimmed)
                addLog("\(GroqTranscriber.lastInfo) · raw: \(text.prefix(60))")
                if !cleaned.isEmpty {
                    return hinglish ? await GroqTranscriber.ensureRoman(cleaned, apiKey: groqKeyTrimmed) : cleaned
                }
            } catch {
                addLog("AI cleanup failed, using raw text: \(error.localizedDescription)")
            }
        }
        guard hinglish else { return text }
        guard !geminiKey.isEmpty else { return await GroqTranscriber.ensureRoman(text, apiKey: groqKeyTrimmed) }
        let started = Date()
        do {
            let roman = try await CloudTranscriber.romanizeHinglish(text, model: cloudModel, apiKey: geminiKey)
            addLog(String(format: "Roman Hinglish via Gemini text in %.1fs", Date().timeIntervalSince(started)))
            return roman.isEmpty ? text : roman
        } catch {
            addLog("Romanize failed, keeping Hindi text: \(error.localizedDescription)")
            return text
        }
    }

    /// Sarvam gives Roman Hinglish directly; optional Groq AI cleanup adds punctuation/removes fillers.
    private func transcribeWithSarvam(_ clip: [Float]) async throws -> String {
        let text = try await SarvamTranscriber.transcribe(clip, language: language, apiKey: sarvamKeyTrimmed)
        addLog("Sarvam: \(SarvamTranscriber.lastInfo) · raw: \(text.prefix(60))")
        lastRaw = text
        guard !text.isEmpty else { return text }
        guard aiCleanup else { addLog("AI cleanup is off (Engine → AI cleanup)"); return text }
        guard !groqKeyTrimmed.isEmpty else { addLog("AI cleanup skipped: add your Groq key in Engine"); return text }
        do {
            let cleaned = try await GroqTranscriber.cleanUp(raw: text, language: language, customWords: customWords,
                                                            context: linkContext, polish: polish, apiKey: groqKeyTrimmed)
            addLog(GroqTranscriber.lastInfo)
            return cleaned.isEmpty ? text : cleaned
        } catch {
            addLog("AI cleanup failed, using Sarvam text: \(error.localizedDescription)")
            return text
        }
    }

    @Published private(set) var testResult = ""

    func testCloud() {
        testResult = "Testing…"
        Task {
            do {
                if cloudProvider == "sarvam" {
                    // Half a second of near-silence: checks key + network for a tiny cost.
                    let started = Date()
                    _ = try await SarvamTranscriber.transcribe([Float](repeating: 0.0005, count: 8_000),
                                                               language: language, apiKey: sarvamKeyTrimmed)
                    testResult = String(format: "✅ Sarvam connected in %.1fs (%@)", Date().timeIntervalSince(started), SarvamTranscriber.lastInfo)
                } else if cloudProvider == "groq" {
                    let secs = try await GroqTranscriber.testConnection(apiKey: groqKeyTrimmed)
                    GroqTranscriber.chatModel = ""   // re-pick the best available AI model
                    let ids = try await GroqTranscriber.availableModels(apiKey: groqKeyTrimmed)
                    let ai = GroqTranscriber.pickChatModel(from: ids) ?? "none"
                    GroqTranscriber.chatModel = ai == "none" ? "" : ai
                    UserDefaults.standard.set(GroqTranscriber.chatModel, forKey: "groqChatModel")
                    testResult = String(format: "✅ Groq connected in %.1fs. AI cleanup model: %@", secs, ai)
                } else {
                    let secs = try await CloudTranscriber.testConnection(model: cloudModel, apiKey: geminiKey)
                    testResult = String(format: "✅ Connected in %.1fs. Key and model work. (%@)", secs, CloudTranscriber.lastInfo)
                }
            } catch {
                testResult = "❌ " + Self.friendly(error)
                if let u = error as? URLError { addLog("Network error \(u.code.rawValue) for \(u.failingURL?.host ?? "?")") }
            }
            addLog("Test connection: \(testResult)")
        }
    }

    static let hindiPrompt = "नमस्ते, आप कैसे हैं? मेरा नाम दीपक है। मुझे नहीं पता क्या हुआ।"

    static let hinglishPrompt =
        "Haan bhai, main theek hoon. Aap kaise ho? Mera naam Deepak hai. Mujhe nahi pata kya hua. " +
        "Kal office mein meeting hai, toh please time pe aa jana. Okay, chalo baad mein baat karte hain."

    /// Whisper sometimes outputs tags like [BLANK_AUDIO] or (music) on silence.
    static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: #"\[[^\]]*\]|\((music|silence|noise|inaudible)\)"#, with: "",
                               options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func finish(text: String, error: String?) {
        phase = .idle
        lastError = error
        if !text.isEmpty {
            lastText = text
            history.insert(text, at: 0)
            history = Array(history.prefix(50))
            UserDefaults.standard.set(history, forKey: "history")
        }
        resetIdleTimer()
        var reply = linkStatus(ok: !text.isEmpty, error: error)
        reply.resultId = UUID().uuidString
        reply.text = text
        lastReply = reply
        answerWaiters(reply)
        publish(newResult: text, error: error)
    }

    // MARK: Hand-off to the keyboard

    private func publish(newResult: String? = nil, error: String? = nil) {
        var payload = SharedStore.read() ?? SharedPayload()
        if payload.phase != phase.rawValue { payload.phaseChangedAt = Date().timeIntervalSince1970 }
        payload.phase = phase.rawValue
        payload.sessionActive = sessionActive
        payload.updatedAt = Date().timeIntervalSince1970
        if let newResult {
            payload.resultId = UUID().uuidString
            payload.text = newResult
            payload.error = error
        }
        SharedStore.write(payload)
        DictateIPC.post(newResult != nil ? DictateIPC.result : DictateIPC.state)
    }

    // MARK: Deep link from the keyboard: dictate://start

    func handle(url: URL) {
        guard url.scheme == DictateIPC.urlScheme else { return }
        if url.host == "start" {
            startRecording()
            showReturnHint = true
        }
    }

    func clearHistory() {
        history = []
        UserDefaults.standard.removeObject(forKey: "history")
    }
}
