import Foundation

// Ports of frontend/src/audio/positionTracking.ts and scoreLines.ts. The
// onset grouping in particular must stay identical to the backend's
// (app/services/score_timeline.py): the tracker reports an index into that
// sequence, and this is how the app maps it back to a place on the sheet.

/// Notes within this many pixels of each other (same page and measure) are
/// one simultaneous onset. Must match score_timeline.ONSET_X_TOLERANCE.
let onsetXTolerance: Double = 8

/// The score's notes grouped into simultaneous onsets, in reading order.
func buildOnsets(_ boxes: [NoteBoundingBox]) -> [[NoteBoundingBox]] {
    let ordered = boxes.sorted { a, b in
        if a.pageIndex != b.pageIndex { return a.pageIndex < b.pageIndex }
        if a.measureIndex != b.measureIndex { return a.measureIndex < b.measureIndex }
        if a.x != b.x { return a.x < b.x }
        return a.y < b.y
    }
    var onsets: [[NoteBoundingBox]] = []
    for box in ordered {
        if let first = onsets.last?.first,
           first.pageIndex == box.pageIndex,
           first.measureIndex == box.measureIndex,
           abs(box.x - first.x) <= onsetXTolerance {
            onsets[onsets.count - 1].append(box)
        } else {
            onsets.append([box])
        }
    }
    return onsets
}

/// One staff system as the reader sees it.
struct ScoreLine: Equatable, Sendable {
    var pageIndex: Int
    /// Vertical extent on the page, in the page image's own pixels.
    var top: Double
    var bottom: Double
    /// Onset indices on it: `firstOnset` inclusive, `endOnset` exclusive.
    var firstOnset: Int
    var endOnset: Int
}

/// How far x may drop between consecutive onsets before it reads as the
/// reading position wrapping to the next staff row.
private let xResetDrop: Double = 50
/// Rows closer than this fraction of the typical row gap may be the two
/// halves of one grand staff.
private let sameSystemRatio: Double = 0.6
/// A row covering a single clef spans about this much or less; a grand
/// staff spans 26-43 semitones on real sheets.
private let singleClefSemitones = 20
/// A piano system is a treble row over a bass row -- two, never more.
private let maxRowsPerSystem = 2

private let noteNames = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]

/// "C#4" -> 61; nil for anything else (the frontend's /^([A-G]#?)(-?\d+)$/).
func pitchToMidi(_ pitch: String) -> Int? {
    var rest = Substring(pitch)
    guard let letter = rest.first, "ABCDEFG".contains(letter) else { return nil }
    rest = rest.dropFirst()
    var name = String(letter)
    if rest.first == "#" {
        name.append("#")
        rest = rest.dropFirst()
    }
    let digits = rest.first == "-" ? rest.dropFirst() : rest
    guard !digits.isEmpty, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber),
          let octave = Int(rest),
          let index = noteNames.firstIndex(of: name)
    else { return nil }
    return (octave + 1) * 12 + index
}

/// Spread of pitches in a row, ignoring outliers at either end.
private func pitchSpan(_ pitches: [Int]) -> Int {
    if pitches.count < 4 { return 0 }
    let sorted = pitches.sorted()
    return sorted[Int(Double(sorted.count) * 0.9)] - sorted[Int(Double(sorted.count) * 0.1)]
}

/// Groups onsets into the lines a reader sees -- one staff system each.
///
/// Within a system the reading position moves left to right, so x dropping
/// back to the margin means "next row". On piano music a system is two rows
/// (treble and bass), much closer together than consecutive systems are, so
/// rows are merged when their gap is well under the typical one -- but only
/// when each covers a single clef, since OMR often interleaves both staves
/// into one row already and merging those would weld two systems together.
func buildLines(_ onsets: [[NoteBoundingBox]]) -> [ScoreLine] {
    struct Row {
        var line: ScoreLine
        var lastX: Double
        var pitches: [Int]
    }

    // 1. Split into rows wherever the page changes or x jumps backwards.
    var rows: [Row] = []
    for (index, onset) in onsets.enumerated() {
        guard let pageIndex = onset.first?.pageIndex else { continue }
        let x = onset.map(\.x).min()!
        let top = onset.map(\.y).min()!
        let bottom = onset.map { $0.y + $0.height }.max()!
        if let current = rows.last, pageIndex == current.line.pageIndex, x >= current.lastX - xResetDrop {
            rows[rows.count - 1].line.top = min(current.line.top, top)
            rows[rows.count - 1].line.bottom = max(current.line.bottom, bottom)
            rows[rows.count - 1].line.endOnset = index + 1
        } else {
            rows.append(Row(
                line: ScoreLine(pageIndex: pageIndex, top: top, bottom: bottom, firstOnset: index, endOnset: index + 1),
                lastX: x,
                pitches: []
            ))
        }
        rows[rows.count - 1].lastX = x
        rows[rows.count - 1].pitches += onset.compactMap { pitchToMidi($0.pitch) }
    }

    // 2. Merge the row pairs that are really one grand staff, against a
    //    gap threshold taken from the data rather than a pixel distance.
    var gaps: [Double] = []
    for i in rows.indices.dropFirst() where rows[i].line.pageIndex == rows[i - 1].line.pageIndex {
        gaps.append(rows[i].line.top - rows[i - 1].line.bottom)
    }
    if gaps.isEmpty { return rows.map(\.line) }
    let typicalGap = gaps.sorted()[gaps.count / 2]

    var merged: [Row] = []
    var rowsIn: [Int] = []
    for row in rows {
        if let previous = merged.last,
           previous.line.pageIndex == row.line.pageIndex,
           rowsIn[rowsIn.count - 1] < maxRowsPerSystem,
           pitchSpan(previous.pitches) <= singleClefSemitones,
           pitchSpan(row.pitches) <= singleClefSemitones,
           row.line.top - previous.line.bottom < typicalGap * sameSystemRatio {
            rowsIn[rowsIn.count - 1] += 1
            let last = merged.count - 1
            merged[last].line.bottom = max(previous.line.bottom, row.line.bottom)
            merged[last].line.top = min(previous.line.top, row.line.top)
            merged[last].line.endOnset = row.line.endOnset
            merged[last].pitches += row.pitches
        } else {
            rowsIn.append(1)
            merged.append(row)
        }
    }
    return merged.map(\.line)
}

/// Index of the line an onset falls on; the last line if it is past the
/// end, nil with no lines at all.
func lineIndex(forOnset onset: Int, in lines: [ScoreLine]) -> Int? {
    if let index = lines.firstIndex(where: { onset >= $0.firstOnset && onset < $0.endOnset }) {
        return index
    }
    return lines.isEmpty ? nil : lines.count - 1
}
