import AVFoundation
import Foundation
import Observation

/// One listening session: the microphone streamed to the server's tracker
/// over /ws/track-audio, and the score position it reports coming back.
///
/// The protocol is the website's (see backend/app/routers/audio_ws.py):
///   * an INIT text frame with the score's notes, before any audio;
///   * binary frames of 16 kHz mono PCM16, ~75 ms each;
///   * HINT (the reader picked a line) and VIEWPORT (the onsets the model
///     may consider) text frames whenever those change;
///   * one JSON reply per audio frame, POSITION once INIT'd.
@MainActor
@Observable
final class TrackingSession {
    private(set) var isListening = false
    private(set) var error: String?
    /// Loudness of the latest chunk the server heard (PCM16 RMS), for the
    /// level meter -- the first thing to look at when tracking goes wrong.
    private(set) var level: Double = 0

    /// Called with each reported onset index.
    var onPosition: ((Int) -> Void)?

    private let capture = AudioCapture()
    private var socket: URLSessionWebSocketTask?
    private var tasks: [Task<Void, Never>] = []

    private struct Init: Encodable {
        let type = "INIT"
        let notes: [NoteBoundingBox]
    }

    private struct Hint: Encodable {
        let type = "HINT"
        let onsetIndex: Int
        let firm: Bool
    }

    private struct Viewport: Encodable {
        let type = "VIEWPORT"
        let firstOnset: Int
        let lastOnset: Int
    }

    /// Starts listening. Returns whether it got going; `error` says why not.
    @discardableResult
    func start(notes: [NoteBoundingBox]) async -> Bool {
        guard !isListening else { return true }
        error = nil
        guard await AudioCapture.requestPermission() else {
            error = AudioCapture.CaptureError.permissionDenied.errorDescription
            return false
        }

        let socket = URLSession.shared.webSocketTask(with: ServerConfig.trackingSocketURL)
        socket.maximumMessageSize = 4 * 1024 * 1024
        self.socket = socket
        socket.resume()

        do {
            // The score goes over before any audio, so the server tracks
            // position rather than just detecting notes.
            try await socket.send(.string(Self.json(Init(notes: notes))))
            try capture.start { chunk in
                socket.send(.data(chunk)) { _ in }
            }
        } catch {
            finish(error: error is AudioCapture.CaptureError
                ? error.localizedDescription
                : "Couldn't reach the server to follow along: \(error.localizedDescription)")
            return false
        }

        isListening = true
        tasks.append(Task { [weak self] in await self?.receive(from: socket) })
        tasks.append(Task { [weak self] in await self?.watchInterruptions() })
        return true
    }

    func stop() {
        finish(error: nil)
    }

    /// The reader says where they are. `firm` for a tap on a line.
    func sendHint(onset: Int, firm: Bool) {
        send(Hint(onsetIndex: onset, firm: firm))
    }

    /// Confines the model to onsets `first...last`.
    func sendViewport(first: Int, last: Int) {
        send(Viewport(firstOnset: first, lastOnset: last))
    }

    // MARK: Plumbing

    private func send(_ message: some Encodable) {
        guard isListening, let socket else { return }
        socket.send(.string(Self.json(message))) { _ in }
    }

    private static func json(_ value: some Encodable) -> String {
        String(decoding: (try? JSONEncoder().encode(value)) ?? Data("{}".utf8), as: UTF8.self)
    }

    private func receive(from socket: URLSessionWebSocketTask) async {
        let decoder = JSONDecoder()
        while !Task.isCancelled {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await socket.receive()
            } catch {
                if isListening, socket === self.socket {
                    finish(error: "Lost the connection to the server. Tap Record to try again.")
                }
                return
            }
            let data: Data? = switch message {
            case .string(let text): Data(text.utf8)
            case .data(let bytes): bytes
            @unknown default: nil
            }
            guard let data, let reply = try? decoder.decode(TrackingMessage.self, from: data) else { continue }
            if let rms = reply.rms { level = rms }
            if reply.type == "POSITION", let onset = reply.onsetIndex {
                onPosition?(onset)
            }
        }
    }

    /// A phone call or another app taking the microphone ends the session
    /// rather than leaving it silently deaf.
    private func watchInterruptions() async {
        for await note in NotificationCenter.default.notifications(named: AVAudioSession.interruptionNotification) {
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began
            else { continue }
            if isListening { finish(error: "Listening stopped: something else took the microphone.") }
            return
        }
    }

    private func finish(error message: String?) {
        capture.stop()
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        isListening = false
        level = 0
        if let message { error = message }
    }
}
