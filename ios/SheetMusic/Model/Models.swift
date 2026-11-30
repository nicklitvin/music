import Foundation

// The wire formats, mirroring backend/app/models.py (and frontend's
// lib/types.ts). Field names are the JSON ones, so the default Codable
// synthesis is the mapping.

/// One recognised note: where it sits on its page image (in that image's
/// own pixels) and what it is.
struct NoteBoundingBox: Codable, Hashable, Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var note: String
    var pitch: String
    var measureIndex: Int
    var pageIndex: Int
}

/// GET /api/process-score/{id}: how a background recognition job is doing.
struct ProcessScoreJob: Decodable, Sendable {
    enum Status: String, Decodable, Sendable {
        case queued, running, done, failed
    }

    var jobId: String
    var status: Status
    var pagesDone: Int
    var pagesTotal: Int?
    var queuePosition: Int
    /// What the server's worker is doing right now, e.g. "Extracting noteheads".
    var stage: String?
    /// The server's own estimate; it knows whether pages run at once.
    var secondsLeft: Int?
    var cpuSeconds: Double?
    /// Set when the worker is alive but barely running (out of memory, say).
    var warning: String?
    var error: String?
}

/// GET /api/process-score/{id}/result: everything recognition produced.
struct ProcessScoreResponse: Decodable, Sendable {
    struct Page: Decodable, Sendable {
        var pageIndex: Int
        var imageBase64: String
        var width: Int
        var height: Int
    }

    var scoreId: String
    var musicXml: String
    var boundingBoxes: [NoteBoundingBox]
    var pages: [Page]
}

/// Frames the tracking websocket sends back, one per audio chunk:
/// NOTE_DETECTION before INIT, POSITION after.
struct TrackingMessage: Decodable, Sendable {
    var type: String
    var notes: [String]?
    var confidence: Double?
    var rms: Double?
    var onsetIndex: Int?
    var positionConfidence: Double?
}

// MARK: - What the app keeps on the device

/// A page image saved with a score.
struct ScorePageInfo: Codable, Hashable, Sendable {
    var pageIndex: Int
    var width: Int
    var height: Int
    var fileName: String
}

/// A score in the library. Its notes, MusicXML and original PDF sit in
/// files alongside (see ScoreStore), so listing the library stays cheap.
struct ScoreRecord: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var title: String
    var uploadDate: Date
    var sortOrder: Int
    var pages: [ScorePageInfo]

    static func == (lhs: ScoreRecord, rhs: ScoreRecord) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.sortOrder == rhs.sortOrder && lhs.pages == rhs.pages
    }

    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// An upload that hasn't finished processing. Saved with its PDF so a
/// relaunch resumes it and a backend restart just means resubmitting.
struct PendingUploadRecord: Codable, Identifiable, Sendable {
    var id: String
    var fileName: String
    var startedAt: Date
    var pageCount: Int?
    var pagesDone: Int?
    var queuePosition: Int?
    var error: String?
}
