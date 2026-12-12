import AVFoundation

/// Captures microphone audio as 16 kHz mono Float32, the format Whisper expects.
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

    init() {
        // Plugging in headphones / AirPods changes the input format and stops the engine: restart it.
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                               object: engine, queue: .main) { [weak self] _ in
            guard let self, self.isRunning else { return }
            self.isRunning = false
            self.engine.inputNode.removeTap(onBus: 0)
            do { try self.start() } catch { self.onStoppedUnexpectedly?() }
        }
    }

    func start() throws {
        guard !isRunning else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, let converter = AVAudioConverter(from: format, to: target) else {
            throw RecorderError.noInput
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            self?.process(buffer, converter: converter)
        }
        engine.prepare()
        try engine.start()
        isRunning = true
    }

    func stop() {
        guard isRunning else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRunning = false
        lock.withLock { capturing = false; samples = [] }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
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
