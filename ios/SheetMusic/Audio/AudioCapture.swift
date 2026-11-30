import AVFoundation

/// The microphone, as the tracker wants it: 16 kHz mono PCM16, in chunks
/// of 1200 samples (75 ms) -- what the website's AudioWorklet sends.
///
/// This is the main thing a native app does better than the website. The
/// session runs in `.measurement` mode, which switches off the system's
/// voice processing (echo cancellation, noise suppression, automatic gain).
/// In Safari that processing treated a held piano note as noise to remove:
/// the same iPhone delivered the playing about 20x quieter than its own
/// Voice Memos recording, and tracking never left the first line.
final class AudioCapture: @unchecked Sendable {
    static let sampleRate: Double = 16_000
    static let chunkSamples = 1200

    enum CaptureError: LocalizedError {
        case permissionDenied
        case noInput
        case unsupportedFormat

        var errorDescription: String? {
            switch self {
            case .permissionDenied: "Microphone access is off. Turn it on in Settings › Sheet Music."
            case .noInput: "No microphone is available."
            case .unsupportedFormat: "The microphone's audio format isn't supported."
            }
        }
    }

    private let engine = AVAudioEngine()
    private let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: AudioCapture.sampleRate,
        channels: 1,
        interleaved: true
    )!
    private var converter: AVAudioConverter?
    // Touched only on the tap's thread once running.
    private var pending: [Int16] = []
    private var onChunk: (@Sendable (Data) -> Void)?

    static func requestPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    /// Starts the microphone. `onChunk` is called on an audio thread with
    /// each 1200-sample chunk, as little-endian PCM16 bytes.
    func start(onChunk: @escaping @Sendable (Data) -> Void) throws {
        guard AVAudioApplication.shared.recordPermission == .granted else { throw CaptureError.permissionDenied }

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: [])
        try session.setActive(true)

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.channelCount > 0, inputFormat.sampleRate > 0 else { throw CaptureError.noInput }
        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw CaptureError.unsupportedFormat
        }
        self.converter = converter
        self.onChunk = onChunk
        pending.removeAll(keepingCapacity: true)

        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            self?.convert(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        converter = nil
        onChunk = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func convert(_ buffer: AVAudioPCMBuffer) {
        guard let converter, let onChunk else { return }
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }

        // The converter keeps its resampling state between calls; hand it
        // this buffer once, then tell it there is nothing more for now.
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, let samples = output.int16ChannelData?[0] else { return }

        pending.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(output.frameLength)))
        while pending.count >= Self.chunkSamples {
            // iOS is little-endian, which is what the server reads.
            let data = Array(pending[0..<Self.chunkSamples]).withUnsafeBufferPointer { Data(buffer: $0) }
            pending.removeFirst(Self.chunkSamples)
            onChunk(data)
        }
    }
}
