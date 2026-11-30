import XCTest
@testable import SheetMusic

// Ported from frontend/src/audio/scoreLines.test.ts and
// positionTracking.test.ts: the same cases, so the two clients group a
// score into the same onsets and lines.

private func note(_ x: Double, _ y: Double, _ measure: Int, page: Int = 0, pitch: String = "C4") -> NoteBoundingBox {
    NoteBoundingBox(x: x, y: y, width: 10, height: 20, note: "quarter", pitch: pitch, measureIndex: measure, pageIndex: page)
}

/// Two grand-staff systems: a treble row and a bass row close together,
/// with a much bigger gap to the next system.
private func twoSystems(page: Int = 0) -> [NoteBoundingBox] {
    [
        note(100, 100, 1, page: page), note(200, 100, 1, page: page), note(300, 100, 2, page: page),
        note(100, 180, 1, page: page), note(200, 180, 1, page: page), note(300, 180, 2, page: page),
        note(100, 600, 3, page: page), note(200, 600, 3, page: page), note(300, 600, 4, page: page),
        note(100, 680, 3, page: page), note(200, 680, 3, page: page), note(300, 680, 4, page: page),
    ]
}

final class OnsetTests: XCTestCase {
    func testGroupsNotesAtTheSameXIntoOneOnsetInReadingOrder() {
        let onsets = buildOnsets([
            note(200, 50, 1, pitch: "G4"),
            note(100, 50, 1, pitch: "C4"),
            note(104, 80, 1, pitch: "E4"),
        ])
        XCTAssertEqual(onsets.map { $0.map(\.pitch) }, [["C4", "E4"], ["G4"]])
    }

    func testSeparatesOnsetsMoreThanTheToleranceApart() {
        XCTAssertEqual(buildOnsets([note(100, 50, 1), note(100 + onsetXTolerance + 1, 50, 1)]).count, 2)
    }

    func testOrdersByPageThenMeasureThenX() {
        let onsets = buildOnsets([
            note(10, 0, 0, page: 1, pitch: "later"),
            note(500, 0, 2, page: 0, pitch: "mid"),
            note(900, 0, 1, page: 0, pitch: "first"),
        ])
        XCTAssertEqual(onsets.map { $0[0].pitch }, ["first", "mid", "later"])
    }

    func testPitchToMidi() {
        XCTAssertEqual(pitchToMidi("C4"), 60)
        XCTAssertEqual(pitchToMidi("A#-1"), 10)
        XCTAssertNil(pitchToMidi("H2"))
        XCTAssertNil(pitchToMidi("C"))
    }
}

final class LineTests: XCTestCase {
    func testTreatsTheTwoStavesOfAGrandStaffAsOneLine() {
        let lines = buildLines(buildOnsets(twoSystems()))
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0].top, 100)
        XCTAssertEqual(lines[0].bottom, 200)
        XCTAssertEqual(lines[1].top, 600)
    }

    func testNeverMergesAcrossAPageBoundary() {
        let lines = buildLines(buildOnsets(twoSystems(page: 0) + twoSystems(page: 1)))
        XCTAssertEqual(lines.map(\.pageIndex), [0, 0, 1, 1])
    }

    func testMapsAnOnsetBackToItsLine() {
        let lines = buildLines(buildOnsets(twoSystems()))
        XCTAssertEqual(lineIndex(forOnset: lines[1].firstOnset, in: lines), 1)
        XCTAssertEqual(lineIndex(forOnset: 0, in: lines), 0)
        XCTAssertEqual(lineIndex(forOnset: 10_000, in: lines), lines.count - 1)
    }

    func testHandlesAScoreWithNoNotes() {
        XCTAssertEqual(buildLines([]), [])
        XCTAssertNil(lineIndex(forOnset: 0, in: []))
    }

    func testNeverFoldsMoreThanAGrandStaffIntoOneLine() {
        var notes: [NoteBoundingBox] = []
        for row in 0..<8 {
            for i in 0..<3 { notes.append(note(100 + Double(i) * 100, Double(row) * 200, row * 2 + 1)) }
        }
        let lines = buildLines(buildOnsets(notes))
        XCTAssertGreaterThanOrEqual(lines.count, 4)
        for line in lines { XCTAssertLessThanOrEqual(line.bottom - line.top, 220) }
        for i in lines.indices.dropFirst() { XCTAssertGreaterThanOrEqual(lines[i].firstOnset, lines[i - 1].endOnset) }
    }

    /// The aliez case: OMR numbers measures per system, so treble and bass
    /// interleave and a row already is a whole system. Merging two of those
    /// would give a band from one system's bass to the next one's treble.
    func testDoesNotWeldOneSystemToTheNext() {
        func systemRow(_ y: Double, _ measure: Int) -> [NoteBoundingBox] {
            (0..<6).flatMap { i in
                [note(100 + Double(i) * 60, y, measure, pitch: "G5"), note(100 + Double(i) * 60, y + 180, measure, pitch: "C2")]
            }
        }
        let lines = buildLines(buildOnsets(systemRow(200, 1) + systemRow(460, 3)))
        XCTAssertEqual(lines.count, 2)
        XCTAssertLessThan(lines[0].bottom, lines[1].top)
    }

    func testStillRejoinsGenuineSingleClefHalves() {
        let treble = (0..<3).map { note(100 + Double($0) * 60, 200, 1, pitch: "G5") }
        let bass = (0..<3).map { note(100 + Double($0) * 60, 260, 1, pitch: "C2") }
        let lines = buildLines(buildOnsets(treble + bass))
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].top, 200)
        XCTAssertEqual(lines[0].bottom, 280)
    }
}

final class FollowPolicyTests: XCTestCase {
    private let viewport = 800.0

    func testCentresTheLineNearTheAnchor() throws {
        let band = LineBand(top: 2000, bottom: 2080)
        let target = try XCTUnwrap(followDecision(scrollTop: 0, line: band, viewportHeight: viewport))
        XCTAssertEqual(2040 - target, viewport * defaultFollowAnchor, accuracy: 0.5)
    }

    func testStaysPutWhenTheLineIsAlreadyInPlace() {
        let band = LineBand(top: 2000, bottom: 2080)
        let settled = 2040 - viewport * defaultFollowAnchor
        XCTAssertNil(followDecision(scrollTop: settled, line: band, viewportHeight: viewport))
    }

    func testNeverScrollsAboveTheTop() {
        let target = followDecision(scrollTop: 500, line: LineBand(top: 10, bottom: 60), viewportHeight: viewport)
        XCTAssertEqual(target, 0)
    }

    func testFollowsTheFirstLineAtOnceAndIgnoresAFlicker() {
        var follower = LineFollower(confirmations: 2)
        XCTAssertEqual(follower.observe(5), 5)
        XCTAssertNil(follower.observe(6))
        XCTAssertNil(follower.observe(5))
        XCTAssertEqual(follower.currentLine, 5)
        XCTAssertNil(follower.observe(6))
        XCTAssertEqual(follower.observe(6), 6)
    }

    func testAResetIsAdoptedSoTheNextChangeStillCounts() {
        var follower = LineFollower()
        _ = follower.observe(3)
        follower.reset(to: 11)
        XCTAssertEqual(follower.currentLine, 11)
        XCTAssertNil(follower.observe(12))
        XCTAssertEqual(follower.observe(12), 12)
    }

    func testVisibleLines() {
        let bands = (0..<10).map { LineBand(top: Double($0) * 300, bottom: Double($0) * 300 + 200) }
        XCTAssertEqual(visibleLines(scrollTop: 650, viewportHeight: 800, bands: bands), [2, 3, 4])
    }

    func testATapLandsOnTheLineUnderItOrTheNearest() {
        let bands = [LineBand(top: 0, bottom: 100), LineBand(top: 300, bottom: 400), LineBand(top: 0, bottom: 0)]
        XCTAssertEqual(lineAt(y: 50, bands: bands), 0)
        XCTAssertEqual(lineAt(y: 260, bands: bands), 1) // in the gap, nearer the second
        XCTAssertEqual(lineAt(y: 5000, bands: bands), 1) // past the end; never the unlaid-out band
        XCTAssertNil(lineAt(y: 0, bands: []))
    }
}

final class UploadLabelTests: XCTestCase {
    func testDurations() {
        XCTAssertEqual(UploadQueue.formatDuration(30), "less than a minute")
        XCTAssertEqual(UploadQueue.formatDuration(200), "about 3 min")
        XCTAssertEqual(UploadQueue.formatDuration(3 * 3600), "about 3h")
        XCTAssertEqual(UploadQueue.formatDuration(3600 + 25 * 60), "about 1h 25min")
    }
}
