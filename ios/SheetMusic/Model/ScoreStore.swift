import Foundation
import Observation
import SwiftUI

/// The library, kept on this device and nowhere else -- the server never
/// stores a sheet (see CLAUDE.md's zero-server-storage rule).
///
/// Plain files under Application Support, one folder per score:
///
///     Scores/<id>/meta.json       ScoreRecord (title, order, page sizes)
///     Scores/<id>/notes.json      [NoteBoundingBox], loaded when opened
///     Scores/<id>/score.musicxml
///     Scores/<id>/source.pdf      the original, to re-run recognition later
///     Scores/<id>/page-<n>.png
///     Uploads/<id>/upload.json    PendingUploadRecord
///     Uploads/<id>/score.pdf
///
/// A score folder is assembled under a temporary name and renamed into
/// place, so a crash mid-save never leaves half a score in the library.
@MainActor
@Observable
final class ScoreStore {
    private(set) var scores: [ScoreRecord] = []
    private(set) var pendingUploads: [PendingUploadRecord] = []

    private let scoresDir: URL
    private let uploadsDir: URL
    private let fileManager = FileManager.default

    nonisolated private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    nonisolated private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    init(root: URL? = nil) {
        let base = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        scoresDir = base.appending(path: "Scores", directoryHint: .isDirectory)
        uploadsDir = base.appending(path: "Uploads", directoryHint: .isDirectory)
        try? fileManager.createDirectory(at: scoresDir, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: uploadsDir, withIntermediateDirectories: true)
        // A save cut off by a crash: never renamed into place, so never shown.
        let leftovers = (try? fileManager.contentsOfDirectory(at: scoresDir, includingPropertiesForKeys: nil)) ?? []
        for leftover in leftovers where leftover.lastPathComponent.hasPrefix(".staging-") {
            try? fileManager.removeItem(at: leftover)
        }
        reload()
    }

    func reload() {
        scores = readAll(in: scoresDir, file: "meta.json", as: ScoreRecord.self)
            .sorted { ($0.sortOrder, $1.uploadDate) < ($1.sortOrder, $0.uploadDate) }
        pendingUploads = readAll(in: uploadsDir, file: "upload.json", as: PendingUploadRecord.self)
            .sorted { $0.startedAt > $1.startedAt }
    }

    private func readAll<T: Decodable>(in dir: URL, file: String, as type: T.Type) -> [T] {
        let folders = (try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder in
            guard !folder.lastPathComponent.hasPrefix("."),
                  let data = try? Data(contentsOf: folder.appending(path: file))
            else { return nil }
            return try? Self.makeDecoder().decode(T.self, from: data)
        }
    }

    // MARK: Scores

    func folder(for scoreId: String) -> URL {
        scoresDir.appending(path: scoreId, directoryHint: .isDirectory)
    }

    func pageURL(_ score: ScoreRecord, _ page: ScorePageInfo) -> URL {
        folder(for: score.id).appending(path: page.fileName)
    }

    func boundingBoxes(for score: ScoreRecord) -> [NoteBoundingBox] {
        guard let data = try? Data(contentsOf: folder(for: score.id).appending(path: "notes.json")) else { return [] }
        return (try? Self.makeDecoder().decode([NoteBoundingBox].self, from: data)) ?? []
    }

    /// Saves a finished recognition result as a new score at the top of the
    /// library, and drops the pending upload it came from. Does nothing if
    /// the upload was cancelled in the meantime.
    func completeUpload(_ result: ProcessScoreResponse, uploadId: String) async throws {
        guard let pending = upload(uploadId) else { return }
        let record = ScoreRecord(
            id: result.scoreId,
            title: pending.fileName.lowercased().hasSuffix(".pdf") ? String(pending.fileName.dropLast(4)) : pending.fileName,
            uploadDate: .now,
            sortOrder: (scores.map(\.sortOrder).min() ?? 0) - 1,
            pages: []
        )
        let destination = folder(for: record.id)
        let staging = scoresDir.appending(path: ".staging-\(UUID().uuidString)", directoryHint: .isDirectory)
        let pdf = uploadPDF(uploadId)
        // Tens of MB of page images: decoded and written off the main thread.
        let saved = try await Task.detached(priority: .utility) {
            try Self.assemble(result, record: record, pdf: pdf, staging: staging, destination: destination)
        }.value

        // Cancelled while that ran: the reader no longer wants it.
        guard self.upload(uploadId) != nil else {
            try? fileManager.removeItem(at: destination)
            return
        }
        scores.removeAll { $0.id == saved.id }
        scores.insert(saved, at: 0)
        deleteUpload(uploadId)
    }

    nonisolated private static func assemble(
        _ result: ProcessScoreResponse,
        record: ScoreRecord,
        pdf: URL,
        staging: URL,
        destination: URL
    ) throws -> ScoreRecord {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            var record = record
            for page in result.pages {
                guard let png = Data(base64Encoded: page.imageBase64) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let name = "page-\(page.pageIndex).png"
                try png.write(to: staging.appending(path: name))
                record.pages.append(ScorePageInfo(pageIndex: page.pageIndex, width: page.width, height: page.height, fileName: name))
            }
            record.pages.sort { $0.pageIndex < $1.pageIndex }
            try makeEncoder().encode(result.boundingBoxes).write(to: staging.appending(path: "notes.json"))
            try Data(result.musicXml.utf8).write(to: staging.appending(path: "score.musicxml"))
            if fileManager.fileExists(atPath: pdf.path) {
                try fileManager.copyItem(at: pdf, to: staging.appending(path: "source.pdf"))
            }
            try makeEncoder().encode(record).write(to: staging.appending(path: "meta.json"))

            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: staging, to: destination)
            return record
        } catch {
            try? fileManager.removeItem(at: staging)
            throw error
        }
    }

    func delete(_ score: ScoreRecord) {
        try? fileManager.removeItem(at: folder(for: score.id))
        scores.removeAll { $0.id == score.id }
    }

    /// Persists a drag-reorder of the library.
    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        scores.move(fromOffsets: source, toOffset: destination)
        for index in scores.indices where scores[index].sortOrder != index {
            scores[index].sortOrder = index
            writeMeta(scores[index])
        }
    }

    private func writeMeta(_ score: ScoreRecord) {
        let url = folder(for: score.id).appending(path: "meta.json")
        try? Self.makeEncoder().encode(score).write(to: url, options: .atomic)
    }

    // MARK: Pending uploads

    func uploadFolder(_ id: String) -> URL {
        uploadsDir.appending(path: id, directoryHint: .isDirectory)
    }

    func uploadPDF(_ id: String) -> URL {
        uploadFolder(id).appending(path: "score.pdf")
    }

    /// Copies a picked PDF into the app and records it as pending.
    func addUpload(copying pdf: URL, fileName: String, pageCount: Int?) throws -> PendingUploadRecord {
        let record = PendingUploadRecord(id: UUID().uuidString.lowercased(), fileName: fileName, startedAt: .now, pageCount: pageCount)
        let folder = uploadFolder(record.id)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        try fileManager.copyItem(at: pdf, to: uploadPDF(record.id))
        try Self.makeEncoder().encode(record).write(to: folder.appending(path: "upload.json"), options: .atomic)
        pendingUploads.insert(record, at: 0)
        return record
    }

    func updateUpload(_ id: String, _ change: (inout PendingUploadRecord) -> Void) {
        guard let index = pendingUploads.firstIndex(where: { $0.id == id }) else { return }
        change(&pendingUploads[index])
        let url = uploadFolder(id).appending(path: "upload.json")
        try? Self.makeEncoder().encode(pendingUploads[index]).write(to: url, options: .atomic)
    }

    func upload(_ id: String) -> PendingUploadRecord? {
        pendingUploads.first { $0.id == id }
    }

    func deleteUpload(_ id: String) {
        try? fileManager.removeItem(at: uploadFolder(id))
        pendingUploads.removeAll { $0.id == id }
    }

    // MARK: Housekeeping

    /// Bytes the library takes on disk, for the settings screen.
    func bytesUsed() -> Int64 {
        var total: Int64 = 0
        for dir in [scoresDir, uploadsDir] {
            let items = fileManager.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey])
            while let url = items?.nextObject() as? URL {
                total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        return total
    }
}
