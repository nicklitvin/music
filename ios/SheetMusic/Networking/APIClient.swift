import Foundation

/// The backend, which is the same one the website uses:
/// https://scrollsheetmusic.com, nginx in front of FastAPI (see deploy/).
/// Changeable in Settings for a local backend.
enum ServerConfig {
    static let defaultBaseURL = "https://scrollsheetmusic.com"
    static let storageKey = "serverBaseURL"

    static var baseURL: URL {
        let stored = UserDefaults.standard.string(forKey: storageKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = (stored?.isEmpty == false ? stored! : defaultBaseURL)
        return URL(string: text.hasSuffix("/") ? String(text.dropLast()) : text) ?? URL(string: defaultBaseURL)!
    }

    /// The tracking socket on the same host: http(s) -> ws(s).
    static var trackingSocketURL: URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.scheme = components.scheme == "http" ? "ws" : "wss"
        components.path = (components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path) + "/ws/track-audio"
        return components.url!
    }
}

enum APIError: LocalizedError {
    /// The server's verdict on the upload itself (bad file, too large): not
    /// worth retrying.
    case rejected(String)
    /// The server is down or restarting, or unreachable: retry later.
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .rejected(let message), .unavailable(let message): message
        }
    }
}

/// Talks to /api/process-score. Recognition runs as a background job on
/// the server, keyed by the client's score id and idempotent on it, so
/// resubmitting an upload the server already has just returns its job.
struct APIClient: Sendable {
    // Every request has a time limit, so one left hanging by a flaky
    // connection turns into an ordinary error the upload queue retries.
    private static let statusTimeout: TimeInterval = 20
    // The result carries every page image: tens of MB.
    private static let resultTimeout: TimeInterval = 180
    // A 50 MB PDF on a slow mobile connection.
    private static let uploadTimeout: TimeInterval = 600

    var baseURL: URL = ServerConfig.baseURL

    private func url(_ path: String) -> URL {
        baseURL.appending(path: path)
    }

    private func jobPath(_ id: String) -> String {
        "api/process-score/\(id)"
    }

    /// Uploads the PDF and starts recognition, returning once the upload has
    /// landed. `onProgress` gets 0...1 as the body goes out.
    func submitScore(pdf: URL, scoreId: String, onProgress: @escaping @Sendable (Double) -> Void) async throws -> ProcessScoreJob {
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        func field(_ text: String) { body.append(Data(text.utf8)) }
        field("--\(boundary)\r\nContent-Disposition: form-data; name=\"scoreId\"\r\n\r\n\(scoreId)\r\n")
        // The server only accepts a part typed application/pdf.
        field("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"score.pdf\"\r\n")
        field("Content-Type: application/pdf\r\n\r\n")
        body.append(try Data(contentsOf: pdf))
        field("\r\n--\(boundary)--\r\n")

        var request = URLRequest(url: url("api/process-score"), timeoutInterval: Self.uploadTimeout)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await send {
            try await URLSession.shared.upload(for: request, from: body, delegate: UploadProgress(onProgress))
        }
        return try decode(ProcessScoreJob.self, data, response, what: "Upload")
    }

    /// nil: the server has no such job (it restarted, or the result
    /// expired), and the upload needs submitting again.
    func job(_ scoreId: String) async throws -> ProcessScoreJob? {
        let request = URLRequest(url: url(jobPath(scoreId)), timeoutInterval: Self.statusTimeout)
        let (data, response) = try await send { try await URLSession.shared.data(for: request) }
        if (response as? HTTPURLResponse)?.statusCode == 404 { return nil }
        return try decode(ProcessScoreJob.self, data, response, what: "Checking progress")
    }

    func result(_ scoreId: String) async throws -> ProcessScoreResponse? {
        let request = URLRequest(url: url(jobPath(scoreId) + "/result"), timeoutInterval: Self.resultTimeout)
        let (data, response) = try await send { try await URLSession.shared.data(for: request) }
        if (response as? HTTPURLResponse)?.statusCode == 404 { return nil }
        return try decode(ProcessScoreResponse.self, data, response, what: "Fetching the result")
    }

    /// Lets the server drop the result from memory once it's saved here.
    /// Best effort: it expires on its own anyway.
    func discard(_ scoreId: String) async {
        var request = URLRequest(url: url(jobPath(scoreId)), timeoutInterval: Self.statusTimeout)
        request.httpMethod = "DELETE"
        _ = try? await URLSession.shared.data(for: request)
    }

    // MARK: Plumbing

    /// Network failures become `.unavailable`, so the queue retries them.
    private func send(_ call: () async throws -> (Data, URLResponse)) async throws -> (Data, URLResponse) {
        do {
            return try await call()
        } catch let error as URLError where error.code != .cancelled {
            throw APIError.unavailable("Can't reach the server: \(error.localizedDescription)")
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data, _ response: URLResponse, what: String) throws -> T {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let message = "\(what) failed: \(status) \(Self.detail(data) ?? HTTPURLResponse.localizedString(forStatusCode: status))"
            // 5xx is the backend down or restarting (or nginx saying so);
            // anything else is a verdict on the upload itself.
            throw status >= 500 || status == 0 ? APIError.unavailable(message) : APIError.rejected(message)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw APIError.unavailable("\(what) failed: the server sent something unexpected")
        }
    }

    /// FastAPI's error body: {"detail": "..."} or a list of {loc, msg}.
    private static func detail(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let text = object["detail"] as? String { return text }
        if let list = object["detail"] as? [[String: Any]] {
            return list.map { entry in
                let field = (entry["loc"] as? [Any])?.last.map { "\($0)" } ?? ""
                return "\(field): \(entry["msg"] as? String ?? "")"
            }.joined(separator: "; ")
        }
        return nil
    }
}

/// Reports how much of an upload's body has been sent.
private final class UploadProgress: NSObject, URLSessionTaskDelegate, Sendable {
    private let onProgress: @Sendable (Double) -> Void

    init(_ onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        guard totalBytesExpectedToSend > 0 else { return }
        onProgress(Double(totalBytesSent) / Double(totalBytesExpectedToSend))
    }
}
