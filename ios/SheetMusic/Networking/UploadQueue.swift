import Foundation
import Observation
import PDFKit

/// Takes each upload from "PDF on this device" to "score in the library",
/// surviving anything short of the server actually rejecting it: a relaunch
/// resumes from the saved record, a backend restart (which loses the job)
/// gets the PDF resubmitted, and an unreachable server is retried with
/// backoff. Port of frontend/src/lib/uploadQueue.tsx.
@MainActor
@Observable
final class UploadQueue {
    /// What the list shows about an upload beyond its saved record.
    struct Live: Sendable {
        enum Phase: Sendable { case uploading, processing }
        var phase: Phase?
        /// 0...1 while uploading.
        var uploadProgress: Double?
        var stage: String?
        var secondsLeft: Int?
        /// When the server expects to finish, from its last estimate.
        var estimatedEnd: Date?
        var warning: String?
        /// The server couldn't be reached on the last attempt; still retrying.
        var offline = false
    }

    /// How often to ask the server how a sheet is getting on. Pages take
    /// minutes, so there's nothing to gain from asking more often.
    static let pollInterval: Duration = .seconds(5)
    /// While the server can't be reached, back off up to this.
    static let maxRetry: Duration = .seconds(60)

    private(set) var live: [String: Live] = [:]
    /// The furthest each bar has been drawn, so a revised estimate never
    /// moves it backwards.
    @ObservationIgnored private var shownProgress: [String: Double] = [:]

    /// How long recognition usually takes, for before the server's first
    /// estimate: every page runs at once, so about this whatever the length.
    static let typicalSeconds: TimeInterval = 210

    private let store: ScoreStore
    private var api: APIClient { APIClient() }
    /// Uploads with a drive loop running, so a retry can't start a second.
    private var driving = Set<String>()
    /// Picked in this launch and not yet sent: these go straight to the
    /// server instead of first asking whether it already has them.
    private var fresh = Set<String>()
    /// Bumped to cut every poll wait short, e.g. on returning to the app.
    private var wakeGeneration = 0

    init(store: ScoreStore) {
        self.store = store
    }

    /// Picks up whatever was in flight when the app last closed.
    func resumeAll() {
        for upload in store.pendingUploads where upload.error == nil {
            drive(upload.id)
        }
    }

    /// Copies the picked PDF in and starts processing it in the background.
    func start(pickedPDF url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // Fills in the page count before the server reports its own, so the
        // list never shows a bare spinner for minutes.
        let pageCount = PDFDocument(url: url)?.pageCount
        let record = try store.addUpload(copying: url, fileName: url.lastPathComponent, pageCount: pageCount)
        fresh.insert(record.id)
        live[record.id] = Live(phase: .uploading, uploadProgress: 0)
        drive(record.id)
    }

    func retry(_ id: String) {
        store.updateUpload(id) { $0.error = nil }
        live[id] = Live()
        drive(id)
    }

    /// Stops tracking an upload, whether it's still going or has failed.
    func cancel(_ id: String) {
        store.deleteUpload(id)
        live[id] = nil
        shownProgress[id] = nil
        fresh.remove(id)
        let client = api
        Task { await client.discard(id) }
    }

    /// Coming back to the app: check on everything now rather than at the
    /// next tick (or later, after backoff).
    func wake() {
        wakeGeneration += 1
        resumeAll()
    }

    // MARK: The drive loop

    private func drive(_ id: String) {
        guard !driving.contains(id) else { return }
        driving.insert(id)
        Task {
            defer { driving.remove(id) }
            await run(id)
        }
    }

    private func patch(_ id: String, _ change: (inout Live) -> Void) {
        var state = live[id] ?? Live()
        change(&state)
        live[id] = state
    }

    private func fail(_ id: String, _ message: String) {
        store.updateUpload(id) { $0.error = message }
        patch(id) { $0.offline = false; $0.warning = nil }
    }

    private func run(_ id: String) async {
        var delay = Self.pollInterval
        while true {
            // Cancelled, or failed and waiting on a retry.
            guard let record = store.upload(id), record.error == nil else { return }
            let pdf = store.uploadPDF(id)
            guard FileManager.default.fileExists(atPath: pdf.path) else {
                fail(id, "The PDF for this upload was lost — please upload it again")
                return
            }

            do {
                // Picked in this launch: straight to the server. Otherwise ask
                // first whether it already has it, so a relaunch mid-way
                // doesn't upload it again.
                let job: ProcessScoreJob
                if !fresh.contains(id), let existing = try await api.job(id) {
                    job = existing
                } else {
                    patch(id) { $0.phase = .uploading; $0.uploadProgress = 0; $0.offline = false }
                    job = try await api.submitScore(pdf: pdf, scoreId: id) { fraction in
                        Task { @MainActor [weak self] in
                            // URLSession reports every few KB; a redraw per
                            // whole percent is plenty.
                            guard let self else { return }
                            let last = self.live[id]?.uploadProgress ?? 0
                            guard fraction - last >= 0.01 || fraction >= 1 else { return }
                            self.patch(id) { $0.uploadProgress = fraction }
                        }
                    }
                    fresh.remove(id)
                }
                patch(id) { $0.phase = .processing; $0.uploadProgress = nil }

                switch job.status {
                case .failed:
                    fail(id, job.error ?? "Processing failed")
                    return
                case .done:
                    // nil: the result went missing between the two calls (a
                    // restart); go round again and resubmit.
                    if let result = try await api.result(id) {
                        try await store.completeUpload(result, uploadId: id)
                        live[id] = nil
                        shownProgress[id] = nil
                        let client = api
                        Task { await client.discard(id) }
                        return
                    }
                case .queued, .running:
                    store.updateUpload(id) {
                        $0.pagesDone = job.pagesDone
                        $0.pageCount = job.pagesTotal ?? $0.pageCount
                        $0.queuePosition = job.queuePosition
                    }
                    patch(id) {
                        $0.stage = job.stage
                        $0.secondsLeft = job.secondsLeft
                        if let seconds = job.secondsLeft {
                            let end = Date.now.addingTimeInterval(TimeInterval(seconds))
                            // Small revisions every poll would only make the bar wobble.
                            if abs(end.timeIntervalSince($0.estimatedEnd ?? .distantPast)) > 15 {
                                $0.estimatedEnd = end
                            }
                        }
                        $0.warning = job.warning
                        $0.offline = false
                    }
                }
                delay = Self.pollInterval
            } catch APIError.rejected(let message) {
                fail(id, message)
                return
            } catch {
                patch(id) { $0.offline = true }
                delay = min(delay * 2, Self.maxRetry)
            }

            await sleep(delay)
        }
    }

    /// Waits `duration`, or less if `wake()` is called meanwhile.
    private func sleep(_ duration: Duration) async {
        let generation = wakeGeneration
        let deadline = ContinuousClock.now + duration
        while ContinuousClock.now < deadline, generation == wakeGeneration {
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    // MARK: What the list says

    /// 0...1 across the whole trip: the first tenth is sending the PDF, the
    /// rest recognising it, paced by the server's estimate (or by the
    /// pages done, if that's further along). It slows to a crawl near the
    /// end rather than sit full while the last page finishes.
    func progress(for record: PendingUploadRecord, at now: Date = .now) -> Double {
        let state = live[record.id] ?? Live()
        var value = 0.0
        if record.error == nil, state.phase == .uploading {
            value = 0.1 * (state.uploadProgress ?? 0)
        } else if record.error == nil, state.phase == .processing {
            let start = record.startedAt
            let end = state.estimatedEnd ?? start.addingTimeInterval(Self.typicalSeconds)
            let t = now.timeIntervalSince(start) / max(end.timeIntervalSince(start), 1)
            let byTime = t < 0.9 ? max(t, 0) : 0.9 + 0.09 * (1 - exp(-(t - 0.9) * 4))
            let byPages = record.pageCount.map { total in
                total > 0 ? 0.95 * Double(record.pagesDone ?? 0) / Double(total) : 0
            } ?? 0
            value = 0.1 + 0.9 * max(byTime, byPages)
        }
        let shown = max(value, shownProgress[record.id] ?? 0)
        shownProgress[record.id] = shown
        return shown
    }

    /// A word or two under the bar; the bar says how far along it is.
    func statusLabel(for record: PendingUploadRecord, progress: Double) -> String {
        if let error = record.error { return error }
        let state = live[record.id] ?? Live()
        if state.offline { return "Waiting for a connection…" }
        if state.phase == .uploading { return "Uploading…" }
        guard state.phase == .processing else { return "Starting…" }
        if let warning = state.warning { return warning }
        if let position = record.queuePosition, position > 0 { return "Waiting its turn…" }
        return progress >= 0.9 ? "Almost done…" : "Reading the music…"
    }

    nonisolated static func formatDuration(_ seconds: Int) -> String {
        if seconds < 90 { return "less than a minute" }
        let minutes = Int((Double(seconds) / 60).rounded())
        if minutes < 60 { return "about \(minutes) min" }
        let hours = minutes / 60
        let rest = minutes % 60
        return rest > 0 ? "about \(hours)h \(rest)min" : "about \(hours)h"
    }
}
