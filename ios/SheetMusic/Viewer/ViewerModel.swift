import Foundation
import Observation
import SwiftUI

/// Where the sheet is scrolled to, in the scroll column's points.
struct ScrollMetrics: Equatable {
    var top: Double
    var height: Double
}

/// A scroll the model wants made; `id` makes repeats distinct.
struct ScrollRequest: Equatable {
    var y: Double
    var id = UUID()
}

/// The sheet viewer's behaviour, without the views. Port of
/// frontend/src/features/viewer/ScoreViewer.tsx:
///
///   * Tapping a line says "I am here", and that is the source of truth:
///     the highlight moves there, the server is told firmly, and from then
///     on the model is confined to the lines around it.
///   * The sheet scrolls on a confirmed change of line (LineFollower), not
///     on a distance threshold.
///   * Scrolling by hand is only looking around: it never moves the
///     reader's place, and holds the model off for a few seconds after.
@MainActor
@Observable
final class ViewerModel {
    static let pageSpacing: Double = 8
    /// After the reader stops scrolling by hand, the model stays out of the
    /// way this long. The server holds its position for a comparable time.
    static let manualHold: TimeInterval = 4
    /// Lines either side of the reader's line (or, before they have picked
    /// one, of the screen) the model may consider.
    static let lookaheadLines = 2
    static let lookbehindLines = 1

    let score: ScoreRecord
    let notes: [NoteBoundingBox]
    let lines: [ScoreLine]
    let tracking = TrackingSession()

    private(set) var currentLine: Int?
    var scrollRequest: ScrollRequest?
    /// Width the pages are laid out at.
    var width: Double = 0
    var metrics = ScrollMetrics(top: 0, height: 0)

    private let medianLineHeight: Double
    private let pageArrayIndex: [Int: Int]
    private var follower = LineFollower()
    /// Set once the reader has tapped a line: from then on the model is
    /// kept around their line, not around whatever is on screen.
    private var picked = false
    private var holdUntil = Date.distantPast
    private var userScrolling = false

    init(score: ScoreRecord, notes: [NoteBoundingBox]) {
        self.score = score
        self.notes = notes
        lines = buildLines(buildOnsets(notes))
        let heights = lines.map { $0.bottom - $0.top }.sorted()
        medianLineHeight = heights.isEmpty ? 0 : heights[heights.count / 2]
        pageArrayIndex = Dictionary(
            score.pages.enumerated().map { ($0.element.pageIndex, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        tracking.onPosition = { [weak self] onset in self?.handlePosition(onset) }
    }

    // MARK: Layout

    func displayHeight(_ page: ScorePageInfo) -> Double {
        page.width > 0 ? width * Double(page.height) / Double(page.width) : 0
    }

    /// Points per page-image pixel.
    func scale(_ page: ScorePageInfo) -> Double {
        page.width > 0 ? width / Double(page.width) : 0
    }

    private func pageTops() -> [Double] {
        var tops: [Double] = []
        var y = 0.0
        for page in score.pages {
            tops.append(y)
            y += displayHeight(page) + Self.pageSpacing
        }
        return tops
    }

    /// Every line's band in the scroll column.
    private func bands() -> [LineBand] {
        let tops = pageTops()
        return lines.map { line in
            guard let index = pageArrayIndex[line.pageIndex] else { return LineBand(top: 0, bottom: 0) }
            let factor = scale(score.pages[index])
            return LineBand(top: tops[index] + line.top * factor, bottom: tops[index] + line.bottom * factor)
        }
    }

    /// The highlight on a page, in that page's pixels, if the current line
    /// is on it. Capped near a typical line's height: line grouping
    /// occasionally welds two systems together on dense pages, and a band
    /// over both reads as "several lines are highlighted".
    func highlight(onPageAt index: Int) -> (top: Double, height: Double)? {
        guard let currentLine, lines.indices.contains(currentLine) else { return nil }
        let line = lines[currentLine]
        guard pageArrayIndex[line.pageIndex] == index else { return nil }
        let full = line.bottom - line.top
        let capped = medianLineHeight > 0 ? min(full, medianLineHeight * 1.4) : full
        return (line.top + (full - capped) / 2, capped)
    }

    // MARK: What the reader does

    /// A tap on a page, at `y` points down it.
    func tapped(pageAt index: Int, y: Double) {
        let tops = pageTops()
        guard tops.indices.contains(index), let line = lineAt(y: tops[index] + y, bands: bands()) else { return }
        pick(line)
    }

    func toggleListening() {
        if tracking.isListening {
            tracking.stop()
            return
        }
        Task {
            guard await tracking.start(notes: notes) else { return }
            // Start already placed: on the line the reader picked, or else
            // confined to what's on screen, rather than letting the model
            // range over the whole score for the first seconds.
            if picked, let line = follower.currentLine {
                pick(line)
            } else {
                confineToScreen()
            }
        }
    }

    func scrollPhaseChanged(to phase: ScrollPhase) {
        switch phase {
        case .tracking, .interacting, .decelerating:
            userScrolling = true
            holdUntil = .now + Self.manualHold
        case .idle:
            guard userScrolling else { return }
            userScrolling = false
            holdUntil = .now + Self.manualHold
            if !picked { confineToScreen() }
        case .animating:
            // One of ours (or a scroll-to-top tap): not the reader looking around.
            break
        @unknown default:
            break
        }
    }

    // MARK: Following

    private func pick(_ line: Int) {
        guard lines.indices.contains(line) else { return }
        picked = true
        holdUntil = .now + Self.manualHold
        follower.reset(to: line)
        currentLine = line
        tracking.sendHint(onset: lines[line].firstOnset, firm: true)
        confine(line, line)
    }

    private func handlePosition(_ onset: Int) {
        guard let line = lineIndex(forOnset: onset, in: lines) else { return }
        currentLine = line
        guard let changed = follower.observe(line) else { return }
        // The window travels with the reader's line as the model follows it on.
        if picked { confine(changed, changed) }

        guard !userScrolling, Date.now >= holdUntil else { return }
        let bands = bands()
        guard bands.indices.contains(changed),
              let target = followDecision(scrollTop: metrics.top, line: bands[changed], viewportHeight: metrics.height)
        else { return }
        scrollRequest = ScrollRequest(y: target)
    }

    /// Confine the model to a few lines either side of `first`...`last`.
    private func confine(_ first: Int, _ last: Int) {
        guard !lines.isEmpty else { return }
        let low = max(0, first - Self.lookbehindLines)
        let high = min(lines.count - 1, last + Self.lookaheadLines)
        tracking.sendViewport(first: lines[low].firstOnset, last: lines[high].endOnset - 1)
    }

    /// Before the reader has picked a line, the best guess at where they
    /// are is the music on screen.
    private func confineToScreen() {
        let visible = visibleLines(scrollTop: metrics.top, viewportHeight: metrics.height, bands: bands())
        if let first = visible.first, let last = visible.last { confine(first, last) }
    }
}
