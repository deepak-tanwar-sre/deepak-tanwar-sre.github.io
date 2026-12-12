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

/// Stores secrets (the API key) in the iOS Keychain instead of plain UserDefaults.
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
        // Readable while the phone is locked (after first unlock), so background dictation works.
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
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
    static let model = "whisper-large-v3"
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
