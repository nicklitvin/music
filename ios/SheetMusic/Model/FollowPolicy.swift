import Foundation

// Port of frontend/src/features/viewer/followPolicy.ts and tap.ts: when,
// and how far, the sheet scrolls to follow the music, and which line a tap
// lands on. The unit that matters is the line, not a pixel distance: the
// sheet moves when the music reaches a new line and otherwise holds still.

/// A line's extent in the scroll column, in points.
struct LineBand: Equatable, Sendable {
    var top: Double
    var bottom: Double
}

/// Where a followed line is placed, as a fraction of the viewport.
let defaultFollowAnchor = 0.42
/// Don't bother scrolling for less than this fraction of the viewport.
let defaultFollowTolerance = 0.04

/// Scroll offset that centres `line` near the anchor, or nil if it is
/// already near enough. Centring keeps the line before and the line after
/// visible either side.
func followDecision(
    scrollTop: Double,
    line: LineBand,
    viewportHeight: Double,
    anchor: Double = defaultFollowAnchor,
    tolerance: Double = defaultFollowTolerance
) -> Double? {
    guard viewportHeight > 0 else { return nil }
    let centre = (line.top + line.bottom) / 2
    let desired = max(0, centre - viewportHeight * anchor)
    if abs(desired - scrollTop) < viewportHeight * tolerance { return nil }
    return desired
}

/// Indices of the lines at least partly on screen, in order.
func visibleLines(scrollTop: Double, viewportHeight: Double, bands: [LineBand]) -> [Int] {
    bands.indices.filter { bands[$0].bottom >= scrollTop && bands[$0].top <= scrollTop + viewportHeight }
}

/// The line under `y` (an offset in the scroll column), or the nearest one
/// when it falls between lines or in a margin; nil with no lines at all.
func lineAt(y: Double, bands: [LineBand]) -> Int? {
    var best: Int?
    var bestDistance = Double.infinity
    for (index, band) in bands.enumerated() where band.bottom > band.top {
        let distance = y < band.top ? band.top - y : (y > band.bottom ? y - band.bottom : 0)
        if distance < bestDistance {
            bestDistance = distance
            best = index
        }
    }
    return best
}

/// Tracks which line to follow, ignoring one-off flickers: a new line has
/// to be reported `confirmations` times in a row before it is followed.
struct LineFollower {
    private(set) var currentLine: Int?
    private var pending: Int?
    private var pendingCount = 0
    let confirmations: Int

    init(confirmations: Int = 2) {
        self.confirmations = confirmations
    }

    /// Feed the latest reported line; returns the line to follow if it just
    /// changed, else nil.
    mutating func observe(_ line: Int) -> Int? {
        if line == currentLine {
            pending = nil
            pendingCount = 0
            return nil
        }
        if line == pending {
            pendingCount += 1
        } else {
            pending = line
            pendingCount = 1
        }
        // The first line seen is adopted at once: nothing on screen is
        // worth protecting yet.
        if currentLine == nil || pendingCount >= confirmations {
            currentLine = line
            pending = nil
            pendingCount = 0
            return line
        }
        return nil
    }

    /// The reader said where they are: adopt it so the next genuine line
    /// change is still detected as a change.
    mutating func reset(to line: Int? = nil) {
        currentLine = line
        pending = nil
        pendingCount = 0
    }
}
