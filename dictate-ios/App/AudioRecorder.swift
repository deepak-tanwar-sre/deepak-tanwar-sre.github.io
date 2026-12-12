import AVFoundation

/// Captures microphone audio as 16 kHz mono Float32, the format Whisper expects. Used on iOS and macOS.
///
/// The engine can keep running while idle (a "Flow session"). A running audio input keeps the app
/// alive in the background (UIBackgroundModes: audio), so the keyboard can start recording later
/// without reopening the app. Samples are only stored while `beginCapture()` is active.
final class AudioRecorder {
    enum RecorderError: LocalizedError {
        case noInput
        var errorDescription: String? { "No microphone input available." }
    }

    /// Called on the audio thread (~10×/s) with the input level (RMS).
    var onLevel: (@Sendable (Float) -> Void)?
    var onStoppedUnexpectedly: (() -> Void)?
    private(set) var isRunning = false

    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Float] = []
    private var capturing = false
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                       channels: 1, interleaved: false)!

    /// Human-readable events for the in-app diagnostics log (called on the main thread).
    var onLog: ((String) -> Void)?

    init() {
        // Another app (e.g. WhatsApp) or a headphone change can reconfigure the audio hardware, which
        // stops our engine. Rebuild the tap and restart, with retries, instead of ending the session.
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                               object: engine, queue: .main) { [weak self] _ in
            guard let self, self.isRunning else { return }
            self.onLog?("Audio route/config changed: restarting mic")
            self.restart()
        }
    }

    func start() throws {
        guard !isRunning else { return }
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        // mixWithOthers: other apps' audio (WhatsApp sounds, music) won't interrupt our session.
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)
        #endif
        try startEngine()
        isRunning = true
    }

    private func startEngine() throws {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, let converter = AVAudioConverter(from: format, to: target) else {
            throw RecorderError.noInput
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            self?.process(buffer, converter: converter)
        }
        engine.prepare()
        try engine.start()
    }

    /// Restart after an interruption or hardware change. Retries with back-off; works in the
    /// background as long as our audio session is still active.
    func restart(attempt: Int = 0) {
        let delays: [TimeInterval] = [0.0, 0.4, 1.0, 2.5]
        DispatchQueue.main.asyncAfter(deadline: .now() + delays[min(attempt, delays.count - 1)]) { [weak self] in
            guard let self, self.isRunning else { return }
            do {
                #if os(iOS)
                try AVAudioSession.sharedInstance().setActive(true)
                #endif
                if self.engine.isRunning { self.engine.stop() }
                try self.startEngine()
                self.onLog?("Mic restarted ✓")
            } catch {
                self.onLog?("Mic restart failed (try \(attempt + 1)): \(error.localizedDescription)")
                if attempt + 1 < delays.count {
                    self.restart(attempt: attempt + 1)
                } else {
                    self.onStoppedUnexpectedly?()
                }
            }
        }
    }

    func stop() {
        guard isRunning else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRunning = false
        lock.withLock { capturing = false; samples = [] }
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    func beginCapture() {
        lock.withLock {
            samples.removeAll(keepingCapacity: true)
            capturing = true
        }
    }

    func endCapture() -> [Float] {
        lock.withLock {
            capturing = false
            defer { samples = [] }
            return samples
        }
    }

    // Runs on the realtime audio thread: keep it light.
    private func process(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        guard lock.withLock({ capturing }) else { return }

        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }

        final class Flag { var fed = false }
        let flag = Flag()
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if flag.fed { status.pointee = .noDataNow; return nil }
            flag.fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let channel = out.floatChannelData?[0] else { return }
        let chunk = Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
        lock.withLock { samples.append(contentsOf: chunk) }

        var sum: Float = 0
        for s in chunk { sum += s * s }
        onLevel?(chunk.isEmpty ? 0 : sqrt(sum / Float(chunk.count)))
    }
}
