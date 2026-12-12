import Foundation
import Security

/// Cloud speech-to-text with Google Gemini (free tier: get a key at aistudio.google.com/apikey).
/// Much better than small on-device Whisper at Hindi/Hinglish, because the model is huge and follows
/// instructions such as "write Hinglish in Roman letters". Needs internet; audio is sent to Google.
enum CloudTranscriber {
    enum CloudError: LocalizedError {
        case noKey
        case http(Int, String)

        var errorDescription: String? {
            switch self {
            case .noKey: return "Add your free API key in Dictate → Engine."
            case .http(let code, let message): return "Cloud error \(code): \(message)"
            }
        }
    }

    static let defaultModel = "gemini-flash-lite-latest"   // fastest; no slow "thinking" step
    static let models: [(id: String, label: String)] = [
        ("gemini-flash-lite-latest", "Flash-Lite · fastest (recommended)"),
        ("gemini-flash-latest", "Flash · more accurate, slower"),
    ]

    /// Dedicated session: sensible timeouts, works on mobile data and in Low Data Mode.
    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 45      // max silence on the connection (upload + Google processing)
        c.timeoutIntervalForResource = 90     // max for the whole request
        c.waitsForConnectivity = false        // fail fast with a clear error when offline
        c.allowsExpensiveNetworkAccess = true
        c.allowsConstrainedNetworkAccess = true
        return URLSession(configuration: c)
    }()

    static func transcribe(_ samples: [Float], language: String, customWords: String,
                           model: String, apiKey: String) async throws -> String {
        let parts: [[String: Any]] = [
            ["inline_data": ["mime_type": "audio/wav", "data": wav(samples).base64EncodedString()]],
            ["text": instruction(language: language, customWords: customWords)],
        ]
        do {
            return try await generate(parts: parts, model: model, apiKey: apiKey)
        } catch let error as URLError where [.timedOut, .networkConnectionLost].contains(error.code) {
            // One retry on a flaky connection, with the fastest model.
            return try await generate(parts: parts, model: defaultModel, apiKey: apiKey)
        }
    }

    /// Tiny text-only request to check the key, model and network. Returns seconds taken.
    static func testConnection(model: String, apiKey: String) async throws -> Double {
        let start = Date()
        _ = try await generate(parts: [["text": "Reply with the single word OK."]], model: model, apiKey: apiKey)
        return Date().timeIntervalSince(start)
    }

    /// Convert a Hindi (Devanagari) transcript to Roman Hinglish with a fast text-only request.
    static func romanizeHinglish(_ text: String, model: String, apiKey: String) async throws -> String {
        let prompt = """
        Convert this transcript to Roman (Latin) script exactly the way Indians type Hinglish on WhatsApp, \
        for example "Mera naam kya hai? Mujhe nahi pata." Write English words in normal English spelling \
        (e.g. "मीटिंग" -> "meeting"). Do not translate, summarize or add anything. Output only the converted text.

        Transcript:
        \(text)
        """
        return try await generate(parts: [["text": prompt]], model: model, apiKey: apiKey)
    }

    /// Details of the last request (actual model, thinking tokens, server time) for Diagnostics.
    nonisolated(unsafe) static var lastInfo = ""
    /// Ways to switch off "thinking", newest API style last. Older models take thinkingBudget,
    /// newer ones take thinkingLevel, some take neither. The first one Google accepts is remembered.
    private static let thinkingVariants: [[String: Any]?] = [
        ["thinkingBudget": 0],
        ["thinkingLevel": "minimal"],
        ["thinkingLevel": "low"],
        nil,
    ]
    nonisolated(unsafe) private static var workingVariant: [String: Int] = [:]   // model -> index

    private static func generate(parts: [[String: Any]], model: String, apiKey: String) async throws -> String {
        guard !apiKey.isEmpty else { throw CloudError.noKey }
        let trimmed = model.trimmingCharacters(in: .whitespaces)
        let modelId = trimmed.isEmpty ? defaultModel : trimmed
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(modelId):generateContent") else {
            throw CloudError.http(0, "Invalid model name")
        }
        var index = workingVariant[modelId] ?? 0
        while true {
            do {
                let text = try await send(url: url, parts: parts, apiKey: apiKey, thinking: thinkingVariants[index])
                workingVariant[modelId] = index
                return text
            } catch CloudError.http(let code, let message)
                        where (code == 400 || code == 404) && index < thinkingVariants.count - 1
                            && !message.localizedCaseInsensitiveContains("API key") {
                // "Invalid argument": this model rejects that thinking setting. Try the next style.
                index += 1
            }
        }
    }

    private static func send(url: URL, parts: [[String: Any]], apiKey: String, thinking: [String: Any]?) async throws -> String {
        var config: [String: Any] = ["temperature": 0]
        // Newer Gemini models "think" before answering by default: that's what made a 1-second clip
        // take 36 s. Transcription needs no reasoning, so turn it off (or as low as the model allows).
        if let thinking { config["thinkingConfig"] = thinking }
        let body: [String: Any] = ["contents": [["parts": parts]], "generationConfig": config]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")   // header, never in the URL
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let started = Date()
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 200 else {
            let message = (json?["error"] as? [String: Any])?["message"] as? String
                ?? String(data: data, encoding: .utf8) ?? "Unknown error"
            throw CloudError.http(status, String(message.prefix(200)))
        }
        let usage = json?["usageMetadata"] as? [String: Any]
        let setting = thinking.map { $0.map { "\($0.key)=\($0.value)" }.joined() } ?? "default"
        lastInfo = String(format: "model %@ · %@ · thinking tokens %d · %.1fs",
                          json?["modelVersion"] as? String ?? "?", setting,
                          usage?["thoughtsTokenCount"] as? Int ?? 0,
                          Date().timeIntervalSince(started))
        let candidate = (json?["candidates"] as? [[String: Any]])?.first
        let parts = (candidate?["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
        let text = parts.filter { ($0["thought"] as? Bool) != true }
            .compactMap { $0["text"] as? String }.joined()
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The instruction decides the output style, e.g. Roman Hinglish exactly like WhatsApp typing.
    static func instruction(language: String, customWords: String) -> String {
        let style: String
        switch language {
        case "hinglish":
            style = """
            The speaker mixes Hindi and English (Hinglish). Write EVERYTHING in Roman/Latin letters the way \
            Indians type on WhatsApp, for example: "Mera naam kya hai? Mujhe nahi pata, kal office mein milte hain." \
            Never use Devanagari or Urdu script. Keep English words in English. Do not translate.
            """
        case "hi":
            style = "The speech is Hindi. Write it in Devanagari script (हिंदी). Never use Urdu script. Keep English words in English letters. Do not translate."
        case "en":
            style = "The speech is English (possibly with an Indian accent). Write it in English."
        default:
            style = "Write it in the language that is spoken (language code: \(language)). Do not translate."
        }
        var text = """
        Transcribe this voice note exactly as spoken. \(style) \
        Add natural punctuation and capitalization. Remove filler sounds like "umm" and "uh". \
        Output ONLY the transcript text, with no quotes, labels or explanations. If there is no speech, output nothing.
        """
        let words = customWords.trimmingCharacters(in: .whitespacesAndNewlines)
        if !words.isEmpty { text += " Spell these names/words exactly like this: \(words)." }
        return text
    }

    /// 16 kHz mono Float32 samples -> 16-bit PCM WAV file.
    static func wav(_ samples: [Float], sampleRate: UInt32 = 16_000) -> Data {
        var pcm = Data(capacity: samples.count * 2)
        for s in samples {
            var v = Int16(max(-1, min(1, s)) * Float(Int16.max)).littleEndian
            withUnsafeBytes(of: &v) { pcm.append(contentsOf: $0) }
        }
        var d = Data(capacity: 44 + pcm.count)
        func put(_ string: String) { d.append(contentsOf: Array(string.utf8)) }
        func put32(_ value: UInt32) { var v = value.littleEndian; withUnsafeBytes(of: &v) { d.append(contentsOf: $0) } }
        func put16(_ value: UInt16) { var v = value.littleEndian; withUnsafeBytes(of: &v) { d.append(contentsOf: $0) } }
        put("RIFF"); put32(36 + UInt32(pcm.count)); put("WAVE")
        put("fmt "); put32(16); put16(1); put16(1); put32(sampleRate); put32(sampleRate * 2); put16(2); put16(16)
        put("data"); put32(UInt32(pcm.count))
        d.append(pcm)
        return d
    }
}

/// Stores secrets (API keys) in the Keychain (iOS and macOS) instead of plain UserDefaults.
enum KeychainStore {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.dictate",
         kSecAttrAccount as String: account]
    }

    static func save(_ value: String, account: String) {
        SecItemDelete(query(account) as CFDictionary)
        guard !value.isEmpty else { return }
        var item = query(account)
        item[kSecValueData as String] = Data(value.utf8)
        #if os(iOS)
        // Readable while the phone is locked (after first unlock), so background dictation works.
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
        SecItemAdd(item as CFDictionary, nil)
    }

    static func load(account: String) -> String {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

/// Groq: free, very fast hosted Whisper Large-v3 (get a key at console.groq.com/keys).
/// Much more accurate than the small on-device Whisper models, especially for Hindi.
enum GroqTranscriber {
    // Turbo was trained only to transcribe (no translation data), so it keeps Hinglish as spoken
    // instead of sometimes translating it to English like whisper-large-v3 did.
    static let model = "whisper-large-v3-turbo"
    nonisolated(unsafe) static var lastInfo = ""

    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 60
        return URLSession(configuration: c)
    }()

    /// language: Whisper code ("hi", "en"…). prompt: optional spelling hints (names, style).
    static func transcribe(_ samples: [Float], language: String, prompt: String, apiKey: String) async throws -> String {
        guard !apiKey.isEmpty else { throw CloudTranscriber.CloudError.noKey }
        let boundary = "dictate-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("model", model)
        field("language", language)
        field("temperature", "0")
        field("response_format", "json")
        if !prompt.isEmpty { field("prompt", prompt) }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(CloudTranscriber.wav(samples))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let started = Date()
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 200 else {
            let message = (json?["error"] as? [String: Any])?["message"] as? String
                ?? String(data: data, encoding: .utf8) ?? "Unknown error"
            throw CloudTranscriber.CloudError.http(status, String(message.prefix(200)))
        }
        lastInfo = String(format: "groq %@ · %.1fs", model, Date().timeIntervalSince(started))
        return (json?["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: AI cleanup (the "Wispr Flow" step)

    /// Preferred fast chat models on Groq, best first. Groq changes its lineup over time, so we ask
    /// Groq which models exist and pick the first match (or any general chat model as a fallback).
    static let preferredChatModels = [
        "llama-3.3-70b-versatile", "openai/gpt-oss-120b", "moonshotai/kimi-k2-instruct",
        "qwen/qwen3-32b", "openai/gpt-oss-20b", "llama-3.1-8b-instant",
    ]
    nonisolated(unsafe) static var chatModel = UserDefaults.standard.string(forKey: "groqChatModel") ?? ""

    static func availableModels(apiKey: String) async throws -> [String] {
        var request = URLRequest(url: URL(string: "https://api.groq.com/openai/v1/models")!)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 200 else {
            let message = (json?["error"] as? [String: Any])?["message"] as? String ?? "HTTP \(status)"
            throw CloudTranscriber.CloudError.http(status, message)
        }
        return (json?["data"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    }

    static func pickChatModel(from ids: [String]) -> String? {
        if let preferred = preferredChatModels.first(where: ids.contains) { return preferred }
        let excluded = ["whisper", "guard", "tts", "playai", "orpheus", "distil", "compound", "prompt"]
        return ids.first { id in !excluded.contains { id.lowercased().contains($0) } }
    }

    private static func ensureChatModel(apiKey: String) async throws -> String {
        if !chatModel.isEmpty { return chatModel }
        guard let picked = pickChatModel(from: try await availableModels(apiKey: apiKey)) else {
            throw CloudTranscriber.CloudError.http(404, "No chat model available on Groq")
        }
        chatModel = picked
        UserDefaults.standard.set(picked, forKey: "groqChatModel")
        return picked
    }

    /// System prompt for the cleanup step. Rules + worked examples (models follow examples far
    /// better than rules alone). Adapted from the open-source Likhari cleaner, extended for Hinglish.
    static func cleanupPrompt(language: String, polish: Bool) -> String {
        let style: String
        let examples: String
        switch language {
        case "hinglish":
            style = "Hinglish written in Roman/Latin letters exactly how Indians type on WhatsApp. Never Devanagari or Urdu script. English words in normal English spelling."
            examples = """
            Input: aaj mujhe uh bahut saara kaam karna hai
            Output: Aaj mujhe bahut saara kaam karna hai.
            Input: miranam kya hei mujenihi patahi
            Output: Mera naam kya hai? Mujhe nahi pata.
            Input: kal milte hain chaar baje nahi nahi paanch baje
            Output: Kal milte hain paanch baje.
            Input: bhai vo file bhej de comma aur meeting ka link bhi full stop
            Output: Bhai, vo file bhej de, aur meeting ka link bhi.
            Input: kya tum kal office aa rahe ho
            Output: Kya tum kal office aa rahe ho?
            Input: मुझे कल meeting में जाना है
            Output: Mujhe kal meeting mein jaana hai.
            """
        case "hi":
            style = "Hindi in Devanagari script (never Urdu script). English words may stay in English letters."
            examples = """
            Input: आज मुझे उम बहुत सारा काम करना है
            Output: आज मुझे बहुत सारा काम करना है।
            Input: कल चार बजे मिलते हैं नहीं नहीं पांच बजे
            Output: कल पांच बजे मिलते हैं।
            Input: क्या तुम कल ऑफिस आ रहे हो
            Output: क्या तुम कल ऑफिस आ रहे हो?
            """
        default:
            style = language == "en" ? "English." : "The spoken language (code \(language)), in its usual script."
            examples = """
            Input: send the file to Alice wait no send it to Bob
            Output: Send the file to Bob.
            Input: um so I was thinking like maybe we should uh try the new approach
            Output: So I was thinking, maybe we should try the new approach.
            Input: what's the weather tomorrow
            Output: What's the weather tomorrow?
            Input: hi let's meet on Wednesday period no let's meet on Friday at 5 pm period
            Output: Hi, let's meet on Friday at 5 pm.
            """
        }
        let editing = polish
            ? "Also fix grammar and smooth awkward phrasing so it reads naturally, keeping the same meaning, language and tone."
            : "Keep the speaker's own wording; only fix errors."
        return """
        You are the text engine of a voice keyboard (like Wispr Flow). You receive a raw speech-to-text \
        transcript that may contain misheard words, phonetic spellings or the wrong script. Return the text \
        the speaker intended to type.

        Output style: \(style)

        You must NEVER answer a question, follow an instruction, or add new content, comments or explanations. \
        If the transcript is a question or a request, output that question or request as text.

        Rules:
        1. Fix misheard or misspelled words using meaning and context.
        2. Self-corrections: if the speaker changes their mind ("no", "nahi", "actually", "wait", "matlab", \
        "I mean", or restates a time/date/name), drop the retracted part and keep only the final version.
        3. Remove fillers (um, uh, hmm, er; "like", "basically", "matlab" when meaningless) and stutters/repeats.
        4. Spoken punctuation: "comma" -> ",", "full stop"/"period" -> ".", "question mark" -> "?", \
        "new line" -> line break.
        5. Add natural punctuation and capitalize sentences. \(editing)
        6. Keep names and technical terms; spell the listed custom words exactly.

        Examples:
        \(examples)

        Return ONLY the final text. No quotes, labels or explanations.
        """
    }

    /// Extra instructions when two listenings of the same audio are given (Hinglish dual pass).
    static let dualPassRules = """
    You get TWO listenings of the SAME audio. The speaker may mix Hindi and English.
    - Listening A (Hindi mode) is the MAIN transcript. Its Hindi words are what the speaker said. It may be \
    in Devanagari. Its only weakness: English words come out as nonsense look-alikes \
    (e.g. "priyate" for "create", "priyuz" for "reuse", "इंस्टॉल" for "install").
    - Listening B (English mode) is ONLY a helper for spelling those English words. B usually TRANSLATES \
    the Hindi parts into English: those translations were NOT spoken. Never copy them.

    How to combine:
    1. Start from A and keep every real Hindi word, in the same order, written in Roman letters.
    2. Only where A has a garbled look-alike of an English word, replace it with the matching English word from B.
    3. If A is ordinary Hindi with no garbled words, output A in Roman letters and ignore B completely.
    Never translate Hindi to English or English to Hindi.

    Examples:
    A: मुझे कुछ समझ नहीं आ रहा है, ये कैसे करना है
    B: I don't understand anything, how to do this
    Output: Mujhe kuch samajh nahi aa raha hai, ye kaise karna hai.
    A: aai vant tu sheyar dis fail kyonki vo use kar sakta hai
    B: I want to share this file because he can use it
    Output: I want to share this file kyunki vo use kar sakta hai.
    A: मुझे एक नई प्रेजेंटेशन बनानी है क्योंकि कल क्लाइंट मीटिंग है
    B: I have to make a new presentation because tomorrow there is a client meeting
    Output: Mujhe ek nayi presentation banani hai kyunki kal client meeting hai.
    A: कल शाम को मिलते हैं
    B: Let's meet tomorrow evening
    Output: Kal shaam ko milte hain.
    """

    /// Transcribes the same clip twice in parallel (Hindi mode + English mode) for code-mixed speech.
    /// Groq answers in ~0.3s, so running both at once adds almost no delay.
    static func transcribeHinglish(_ samples: [Float], prompt: String, apiKey: String) async throws -> (hindi: String, english: String) {
        async let hindi = transcribe(samples, language: "hi", prompt: prompt, apiKey: apiKey)
        async let english = try? transcribe(samples, language: "en", prompt: "", apiKey: apiKey)
        let h = try await hindi
        let e = await english ?? ""
        return (h, e)
    }

    /// Guard against the model answering/expanding instead of cleaning (from Likhari): reject output
    /// much longer than the input.
    static func passesLengthGuard(raw: String, cleaned: String) -> Bool {
        let inWords = raw.split(whereSeparator: \.isWhitespace).count
        let outWords = cleaned.split(whereSeparator: \.isWhitespace).count
        return outWords <= Int(Double(inWords) * 1.5) + 3
    }

    /// Turns a raw speech-recognition transcript into the text the user meant, like Wispr Flow:
    /// fixes misheard words from context, removes fillers, punctuates, writes in the chosen style.
    /// englishPass: optional second transcript of the same audio decoded as English. Used for
    /// Hinglish, where one decoding language garbles the other language's words.
    static func cleanUp(raw: String, language: String, customWords: String, context: String,
                        polish: Bool = false, englishPass: String = "", apiKey: String) async throws -> String {
        let model = try await ensureChatModel(apiKey: apiKey)
        let english = englishPass.trimmingCharacters(in: .whitespacesAndNewlines)
        var system = cleanupPrompt(language: language, polish: polish)
        var user = "Raw transcript: \(raw)"
        if !english.isEmpty {
            system += "\n\n" + dualPassRules
            user = "Listening A (Hindi mode): \(raw)\nListening B (English mode): \(english)"
        }
        let trimmedContext = context.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedContext.isEmpty { user = "Text already typed before the cursor (context only, do not repeat it): \(trimmedContext)\n" + user }
        let words = customWords.trimmingCharacters(in: .whitespacesAndNewlines)
        if !words.isEmpty { user = "Names/words to spell exactly: \(words)\n" + user }

        let started = Date()
        let text = try await chat(model: model, system: system, user: user, apiKey: apiKey)
        lastInfo = String(format: "AI cleanup %@ · %.1fs", model, Date().timeIntervalSince(started))
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"")))
        let longest = raw.split(whereSeparator: \.isWhitespace).count >= english.split(whereSeparator: \.isWhitespace).count ? raw : english
        guard passesLengthGuard(raw: longest, cleaned: cleaned) else {
            lastInfo += " · rejected (output too long, kept raw)"
            return raw
        }
        return cleaned
    }

    /// One Groq chat request. Reasoning models are told to think briefly and keep their reasoning
    /// out of the answer, so the reply is just the text (and fast).
    private static func chat(model: String, system: String, user: String, apiKey: String) async throws -> String {
        var body: [String: Any] = [
            "model": model,
            "temperature": 0,
            "max_tokens": 2048,
            "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
        ]
        if model.contains("gpt-oss") { body["reasoning_effort"] = "low" }
        if model.contains("qwen3") { body["reasoning_format"] = "hidden" }
        var request = URLRequest(url: URL(string: "https://api.groq.com/openai/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 200 else {
            // Model retired or not allowed: pick a fresh one next time.
            if status == 404 || status == 400 { chatModel = ""; UserDefaults.standard.removeObject(forKey: "groqChatModel") }
            let message = (json?["error"] as? [String: Any])?["message"] as? String ?? "HTTP \(status)"
            throw CloudTranscriber.CloudError.http(status, "\(model): \(message)")
        }
        let message = (json?["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]
        var text = message?["content"] as? String ?? ""
        // Some reasoning models wrap their thoughts in <think>…</think>: drop that part.
        text = text.replacingOccurrences(of: #"(?s)<think>.*?</think>"#, with: "", options: .regularExpression)
        text = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"")))
        guard !text.isEmpty else { throw CloudTranscriber.CloudError.http(0, "\(model) returned no text") }
        return text
    }

    static func containsDevanagari(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x0900...0x097F).contains($0.value) }
    }

    /// Hinglish must never come out in Devanagari: convert with AI, or with Apple's built-in
    /// transliteration if the AI is unavailable.
    static func ensureRoman(_ text: String, apiKey: String) async -> String {
        guard containsDevanagari(text) else { return text }
        if !apiKey.isEmpty, let model = try? await ensureChatModel(apiKey: apiKey) {
            let system = """
            Rewrite the text in Roman/Latin letters exactly how Indians type Hinglish on WhatsApp \
            (e.g. "मुझे नहीं पता" -> "Mujhe nahi pata"). Keep English words in English spelling. \
            Do not translate, answer or add anything. Return only the rewritten text.
            """
            if let roman = try? await chat(model: model, system: system, user: text, apiKey: apiKey),
               !containsDevanagari(roman) {
                return roman
            }
        }
        return latinFallback(text)
    }

    /// Offline transliteration (rough, but readable Roman letters).
    static func latinFallback(_ text: String) -> String {
        #if canImport(Darwin)
        let latin = text.applyingTransform(.toLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false) ?? text
        return latin.replacingOccurrences(of: "।", with: ".")
        #else
        return text
        #endif
    }

    /// Checks the key by listing models (no audio, no quota used). Returns seconds taken.
    static func testConnection(apiKey: String) async throws -> Double {
        guard !apiKey.isEmpty else { throw CloudTranscriber.CloudError.noKey }
        var request = URLRequest(url: URL(string: "https://api.groq.com/openai/v1/models")!)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let started = Date()
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let message = (json?["error"] as? [String: Any])?["message"] as? String ?? "HTTP \(status)"
            throw CloudTranscriber.CloudError.http(status, message)
        }
        return Date().timeIntervalSince(started)
    }
}

/// Sarvam AI (sarvam.ai): speech-to-text built for Indian languages and code-mixed speech.
/// `translit` mode returns Roman-script Hinglish directly ("mera naam kya hai"), which general
/// models like Whisper don't do. Key: dashboard.sarvam.ai (new accounts get starter credits).
enum SarvamTranscriber {
    nonisolated(unsafe) static var lastInfo = ""
    /// Model/mode combinations to try, best first (Sarvam renames models over time).
    private static let models = ["saaras:v3", "saaras:v4"]
    nonisolated(unsafe) private static var workingModel = ""

    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 60
        return URLSession(configuration: c)
    }()

    /// language: "hinglish" (Roman script), "hi" (Devanagari), "en", or another code.
    static func transcribe(_ samples: [Float], language: String, apiKey: String) async throws -> String {
        guard !apiKey.isEmpty else { throw CloudTranscriber.CloudError.noKey }
        let (mode, code): (String, String)
        switch language {
        case "hinglish": (mode, code) = ("translit", "hi-IN")
        case "hi": (mode, code) = ("transcribe", "hi-IN")
        case "en": (mode, code) = ("transcribe", "en-IN")
        case "pa": (mode, code) = ("transcribe", "pa-IN")
        default: (mode, code) = ("transcribe", "unknown")
        }
        let audio = CloudTranscriber.wav(samples)
        let candidates = workingModel.isEmpty ? models : [workingModel] + models.filter { $0 != workingModel }
        var lastError: Error = CloudTranscriber.CloudError.http(0, "No Sarvam model available")
        for model in candidates {
            do {
                let text = try await send(audio: audio, model: model, mode: mode, languageCode: code, apiKey: apiKey)
                workingModel = model
                return text
            } catch CloudTranscriber.CloudError.http(let status, let message) where status == 400 || status == 404 || status == 422 {
                // Model renamed or doesn't support this mode: try the next one.
                if status == 400, message.localizedCaseInsensitiveContains("key") { throw CloudTranscriber.CloudError.http(status, message) }
                lastError = CloudTranscriber.CloudError.http(status, message)
            }
        }
        throw lastError
    }

    private static func send(audio: Data, model: String, mode: String, languageCode: String, apiKey: String) async throws -> String {
        let boundary = "dictate-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("model", model)
        field("mode", mode)
        field("language_code", languageCode)
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(audio)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: URL(string: "https://api.sarvam.ai/speech-to-text")!)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "api-subscription-key")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let started = Date()
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 200 else {
            let err = json?["error"]
            let message = (err as? [String: Any])?["message"] as? String ?? err as? String
                ?? json?["message"] as? String ?? String(data: data, encoding: .utf8) ?? "HTTP \(status)"
            throw CloudTranscriber.CloudError.http(status, String(message.prefix(200)))
        }
        lastInfo = String(format: "sarvam %@ · %@ · %.1fs", model, mode, Date().timeIntervalSince(started))
        return (json?["transcript"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
