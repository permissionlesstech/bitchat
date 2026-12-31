//
// RepetitionDetector.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

/// Character autocorrelation measures for repeated-content spam.
///
/// Text is compared as Unicode scalars after `normalize`, so case, spacing,
/// look-alike letters, accents and invisible characters don't hide a repeat.
enum RepetitionDetector {

    /// Folds a message to what a reader sees, for comparison only (never for
    /// display): NFKD turns fullwidth and math-styled letters into plain ones
    /// and splits off accents, then combining marks and invisible characters
    /// are dropped, whitespace runs become one space and the result is
    /// lowercased and capped to `maxLength` scalars.
    static func normalize(_ text: String, maxLength: Int) -> [Int] {
        guard maxLength > 0 else { return [] }
        if let ascii = normalizeASCIIFastPath(text, maxLength: maxLength) {
            return ascii
        }
        // Disguises add at most a few scalars per visible character; bound the work up front.
        let scalars = text.unicodeScalars
        let head = scalars.count > maxLength * 4
            ? String(String.UnicodeScalarView(scalars.prefix(maxLength * 4)))
            : text
        var out: [Int] = []
        out.reserveCapacity(min(maxLength, head.unicodeScalars.count))
        var pendingSpace = false
        for scalar in head.decomposedStringWithCompatibilityMapping.unicodeScalars {
            if out.count >= maxLength { break }
            if isMark(scalar) || isInvisible(scalar) { continue }
            if isWhitespace(scalar) {
                pendingSpace = !out.isEmpty
                continue
            }
            if pendingSpace && out.count < maxLength - 1 { out.append(0x20) }
            pendingSpace = false
            out.append(lowercase(scalar))
        }
        return out
    }

    /// Single-pass UTF-8 normalization for pure ASCII prefixes, skipping NSString
    /// bridging and ICU NFKD decomposition when every scanned byte is `< 0x80`.
    /// Returns `nil` as soon as any non-ASCII byte appears in the prefix window.
    private static func normalizeASCIIFastPath(_ text: String, maxLength: Int) -> [Int]? {
        let scanLimit = maxLength * 4
        let utf8 = text.utf8
        var out: [Int] = []
        out.reserveCapacity(min(maxLength, utf8.count))
        var pendingSpace = false
        var scanned = 0
        for byte in utf8 {
            if scanned >= scanLimit || out.count >= maxLength { break }
            scanned &+= 1
            guard byte < 0x80 else { return nil }
            if byte == 0x20 || (byte >= 0x09 && byte <= 0x0D) {
                pendingSpace = !out.isEmpty
                continue
            }
            if byte < 0x20 || byte == 0x7F {
                continue
            }
            if pendingSpace && out.count < maxLength - 1 {
                out.append(0x20)
            }
            pendingSpace = false
            let lowered = (byte >= 0x41 && byte <= 0x5A) ? (byte &+ 32) : byte
            out.append(Int(lowered))
        }
        return out
    }

    private static func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace
    }

    /// Zero-width and direction controls, soft hyphens and other non-printing characters.
    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .format: return true
        case .control: return !isWhitespace(scalar)
        default: return false
        }
    }

    private static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: return true
        default: return false
        }
    }

    /// Simple one-to-one lowercase mapping; multi-scalar mappings keep the original.
    private static func lowercase(_ scalar: Unicode.Scalar) -> Int {
        let mapped = scalar.properties.lowercaseMapping.unicodeScalars
        guard mapped.count == 1, let first = mapped.first else { return Int(scalar.value) }
        return Int(first.value)
    }

    /// Highest autocorrelation of `text` with itself over shifts 1...n/2: the
    /// fraction of overlapping positions where `text[i] == text[i + lag]`. A
    /// pattern repeated back to back ("aaaa", "buy now buy now") scores 1.0;
    /// ordinary prose stays well below 0.3.
    static func selfSimilarity(_ text: [Int]) -> Double {
        let n = text.count
        guard n >= 2 else { return 0 }
        var best = 0.0
        for lag in 1...(n / 2) {
            let overlap = n - lag
            var matches = 0
            for i in 0..<overlap where text[i] == text[i + lag] { matches += 1 }
            best = max(best, Double(matches) / Double(overlap))
        }
        return best
    }

    /// Whether `selfSimilarity(text) >= threshold`, giving up on each shift as
    /// soon as its mismatches rule it out. Ordinary text fails within a few
    /// characters per shift, where `selfSimilarity` scans every one.
    static func selfSimilarity(_ text: [Int], reaches threshold: Double) -> Bool {
        let n = text.count
        guard n >= 2 else { return threshold <= 0 }
        guard threshold > 0 else { return true }
        // Runs for every incoming message, so it reads the buffer directly.
        return text.withUnsafeBufferPointer { text in
            let ptr = text.baseAddress!
            for lag in 1...(n / 2) {
                let overlap = n - lag
                var minMatches = max(0, min(overlap, Int(threshold * Double(overlap))))
                while minMatches > 0 && Double(minMatches - 1) / Double(overlap) >= threshold {
                    minMatches -= 1
                }
                while minMatches <= overlap && Double(minMatches) / Double(overlap) < threshold {
                    minMatches += 1
                }
                let maxMismatches = overlap - minMatches
                var mismatches = 0
                var possible = true
                var i = 0
                while i < overlap {
                    if ptr[i] != ptr[i &+ lag] {
                        mismatches &+= 1
                        if mismatches > maxMismatches {
                            possible = false
                            break
                        }
                    }
                    i &+= 1
                }
                if possible { return true }
            }
            return false
        }
    }

    /// One diagonal of the cross-correlation: `b[j]` lined up under `a[j + shift]`.
    struct Peak: Equatable {
        let shift: Int
    }

    /// How two texts line up: the peaks used and the share of the longer text they cover.
    struct Alignment: Equatable {
        let peaks: [Peak]
        let matches: Int
        let score: Double
    }

    static func crossSimilarity(_ a: [Int], _ b: [Int], maxPeaks: Int = 3, minRun: Int = 3) -> Double {
        align(a, b, maxPeaks: maxPeaks, minRun: minRun).score
    }

    /// Cross-correlation of two texts that tolerates small edits.
    ///
    /// The first peak is the classic correlation maximum, the shift where the
    /// most characters match. An inserted or deleted character moves the rest
    /// of the text onto a neighboring shift, so up to `maxPeaks - 1` further
    /// peaks add matches from other shifts. Those count only runs of at least
    /// `minRun` consecutive characters, so coincidental single letters don't
    /// add up, and no character of either text is used twice. The score is the
    /// matched characters over the longer length: 1.0 for identical texts, and
    /// a short text never matches a long one.
    static func align(_ a: [Int], _ b: [Int], maxPeaks: Int = 3, minRun: Int = 3) -> Alignment {
        guard !a.isEmpty, !b.isEmpty, maxPeaks > 0 else { return Alignment(peaks: [], matches: 0, score: 0) }
        let shiftCount = a.count + b.count - 1
        let offset = b.count - 1
        let posIndex = PositionIndex(b)
        var rawCounts = [Int](repeating: 0, count: shiftCount)
        accumulateDiagonals(a, positionsInB: posIndex, into: &rawCounts, diagonalCount: shiftCount, offset: offset)

        var usedA = [Bool](repeating: false, count: a.count)
        var usedB = [Bool](repeating: false, count: b.count)
        var peaks: [Peak] = []
        peaks.reserveCapacity(maxPeaks)
        var total = 0

        // Peak 0 uses minRun == 1 with all characters unused, so its exact gain
        // at each shift equals `rawCounts[shift + offset]` without scanning.
        var firstBestGain = 0
        var firstBestShift = 0
        rawCounts.withUnsafeBufferPointer { rawPtr in
            let ptr = rawPtr.baseAddress!
            for idx in 0..<shiftCount {
                let c = ptr[idx]
                if c > firstBestGain {
                    firstBestGain = c
                    firstBestShift = idx - offset
                }
            }
        }
        guard firstBestGain >= 1 else {
            return Alignment(peaks: [], matches: 0, score: 0)
        }
        let firstFrom = max(0, -firstBestShift)
        let firstTo = min(b.count, a.count - firstBestShift)
        _ = runMatches(a, b, shift: firstBestShift, from: firstFrom, to: firstTo,
                       usedA: &usedA, usedB: &usedB, minRun: 1, mark: true)
        peaks.append(Peak(shift: firstBestShift))
        total += firstBestGain

        while peaks.count < maxPeaks {
            var bestGain = 0
            var bestShift = 0
            for idx in 0..<shiftCount {
                let raw = rawCounts[idx]
                if raw <= bestGain || raw < minRun { continue }
                let shift = idx - offset
                let from = max(0, -shift)
                let to = min(b.count, a.count - shift)
                if to - from <= bestGain { continue }
                let gain = runMatches(a, b, shift: shift, from: from, to: to,
                                      usedA: &usedA, usedB: &usedB, minRun: minRun, mark: false)
                if gain > bestGain {
                    bestGain = gain
                    bestShift = shift
                }
            }
            if bestGain < minRun { break }
            let from = max(0, -bestShift)
            let to = min(b.count, a.count - bestShift)
            _ = runMatches(a, b, shift: bestShift, from: from, to: to,
                           usedA: &usedA, usedB: &usedB, minRun: minRun, mark: true)
            peaks.append(Peak(shift: bestShift))
            total += bestGain
        }
        return Alignment(peaks: peaks, matches: total, score: Double(total) / Double(max(a.count, b.count)))
    }

    /// Unused matches at `shift` that sit in runs of at least `minRun`; `mark` claims them.
    private static func runMatches(
        _ a: [Int],
        _ b: [Int],
        shift: Int,
        from: Int,
        to: Int,
        usedA: inout [Bool],
        usedB: inout [Bool],
        minRun: Int,
        mark: Bool
    ) -> Int {
        a.withUnsafeBufferPointer { aBuf in
            b.withUnsafeBufferPointer { bBuf in
                usedA.withUnsafeMutableBufferPointer { uaBuf in
                    usedB.withUnsafeMutableBufferPointer { ubBuf in
                        let aPtr = aBuf.baseAddress!
                        let bPtr = bBuf.baseAddress!
                        let uaPtr = uaBuf.baseAddress!
                        let ubPtr = ubBuf.baseAddress!
                        var gain = 0
                        var runStart = -1
                        var j = from
                        while j <= to {
                            let hit = j < to && !ubPtr[j] && !uaPtr[j &+ shift] && aPtr[j &+ shift] == bPtr[j]
                            if hit {
                                if runStart < 0 { runStart = j }
                            } else if runStart >= 0 {
                                let length = j &- runStart
                                if length >= minRun {
                                    gain &+= length
                                    if mark {
                                        var k = runStart
                                        while k < j {
                                            ubPtr[k] = true
                                            uaPtr[k &+ shift] = true
                                            k &+= 1
                                        }
                                    }
                                }
                                runStart = -1
                            }
                            j &+= 1
                        }
                        return gain
                    }
                }
            }
        }
    }

    /// Flat position table for fast diagonal accumulation: ASCII scalars `0..<128`
    /// index directly into a 128-entry range table without hashing or per-scalar
    /// heap array allocations; non-ASCII scalars fall back to a compact range map.
    struct PositionIndex {
        let asciiRanges: [(start: Int, end: Int)]
        let nonASCIIRanges: [Int: (start: Int, end: Int)]
        let flatPositions: [Int]
        let length: Int

        init(_ text: [Int]) {
            self.length = text.count
            var counts = [Int](repeating: 0, count: 128)
            var nonASCIICounts: [Int: Int] = [:]
            text.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                var i = 0
                while i < buf.count {
                    let p = base[i]
                    if p >= 0 && p < 128 {
                        counts[p] &+= 1
                    } else {
                        nonASCIICounts[p, default: 0] &+= 1
                    }
                    i &+= 1
                }
            }

            var ascii = [(start: Int, end: Int)](repeating: (0, 0), count: 128)
            var cursor = 0
            for code in 0..<128 {
                let c = counts[code]
                if c > 0 {
                    ascii[code] = (cursor, cursor)
                    cursor &+= c
                }
            }
            var nonASCII: [Int: (start: Int, end: Int)] = [:]
            if !nonASCIICounts.isEmpty {
                nonASCII.reserveCapacity(nonASCIICounts.count)
                for (code, c) in nonASCIICounts {
                    nonASCII[code] = (cursor, cursor)
                    cursor &+= c
                }
            }

            var flat = [Int](repeating: 0, count: text.count)
            flat.withUnsafeMutableBufferPointer { flatBuf in
                text.withUnsafeBufferPointer { textBuf in
                    guard let flatPtr = flatBuf.baseAddress, let textPtr = textBuf.baseAddress else { return }
                    var i = 0
                    while i < textBuf.count {
                        let p = textPtr[i]
                        if p >= 0 && p < 128 {
                            let end = ascii[p].end
                            flatPtr[end] = i
                            ascii[p].end = end &+ 1
                        } else if var range = nonASCII[p] {
                            flatPtr[range.end] = i
                            range.end &+= 1
                            nonASCII[p] = range
                        }
                        i &+= 1
                    }
                }
            }
            self.asciiRanges = ascii
            self.nonASCIIRanges = nonASCII
            self.flatPositions = flat
        }
    }

    private static func accumulateDiagonals(
        _ a: [Int],
        positionsInB: PositionIndex,
        into diagonals: inout [Int],
        diagonalCount: Int,
        offset: Int
    ) {
        if diagonals.count < diagonalCount {
            diagonals = [Int](repeating: 0, count: diagonalCount)
        } else {
            diagonals.withUnsafeMutableBufferPointer { buf in
                if let base = buf.baseAddress {
                    base.initialize(repeating: 0, count: diagonalCount)
                }
            }
        }
        let hasNonASCII = !positionsInB.nonASCIIRanges.isEmpty
        diagonals.withUnsafeMutableBufferPointer { countsBuf in
            a.withUnsafeBufferPointer { aBuf in
                positionsInB.asciiRanges.withUnsafeBufferPointer { asciiBuf in
                    positionsInB.flatPositions.withUnsafeBufferPointer { posBuf in
                        guard let countsPtr = countsBuf.baseAddress,
                              let aPtr = aBuf.baseAddress,
                              let asciiPtr = asciiBuf.baseAddress,
                              let posPtr = posBuf.baseAddress else { return }
                        let aCount = aBuf.count
                        var i = 0
                        while i < aCount {
                            let point = aPtr[i]
                            let range: (start: Int, end: Int)
                            if point >= 0 && point < 128 {
                                range = asciiPtr[point]
                            } else if hasNonASCII, let found = positionsInB.nonASCIIRanges[point] {
                                range = found
                            } else {
                                i &+= 1
                                continue
                            }
                            var k = range.start
                            let end = range.end
                            let iPlusOffset = i &+ offset
                            while k < end {
                                countsPtr[iPlusOffset &- posPtr[k]] &+= 1
                                k &+= 1
                            }
                            i &+= 1
                        }
                    }
                }
            }
        }
    }

    /// Where each character occurs in a text, for `alignmentUpperBound`.
    static func positions(_ text: [Int]) -> [Int: [Int]] {
        var positions: [Int: [Int]] = [:]
        positions.reserveCapacity(text.count)
        for (index, point) in text.enumerated() { positions[point, default: []].append(index) }
        return positions
    }

    /// An upper bound on `align(a, b, maxPeaks:).matches`, at a fraction of its cost.
    ///
    /// Every peak sits on a different shift (a claimed shift has nothing left
    /// to claim) and gains at most the matches on its diagonal, so the
    /// `maxPeaks` fullest diagonals bound the total. Counting every diagonal
    /// takes one pass over the character pairs that match, instead of one pass
    /// over the overlap per shift and peak. Pairs whose bound falls short of
    /// the near-copy threshold can skip `align` without changing its verdict.
    static func alignmentUpperBound(_ a: [Int], _ b: [Int], positionsInB: [Int: [Int]], maxPeaks: Int) -> Int {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        // Diagonal `shift` (a[j + shift] == b[j]) is stored at shift + b.count - 1.
        var diagonals = [Int](repeating: 0, count: a.count + b.count - 1)
        let offset = b.count - 1
        diagonals.withUnsafeMutableBufferPointer { counts in
            for (i, point) in a.enumerated() {
                guard let matches = positionsInB[point] else { continue }
                for j in matches { counts[i - j + offset] += 1 }
            }
        }
        return topDiagonalsSum(diagonals, count: diagonals.count, maxPeaks: maxPeaks, limit: min(a.count, b.count))
    }

    /// Fast scratch-buffer variant using a prebuilt flat `PositionIndex` for `b`.
    static func alignmentUpperBound(
        _ a: [Int],
        positionsInB: PositionIndex,
        maxPeaks: Int,
        diagonals: inout [Int]
    ) -> Int {
        guard !a.isEmpty, positionsInB.length > 0 else { return 0 }
        let diagonalCount = a.count + positionsInB.length - 1
        let offset = positionsInB.length - 1
        accumulateDiagonals(a, positionsInB: positionsInB, into: &diagonals, diagonalCount: diagonalCount, offset: offset)
        return topDiagonalsSum(diagonals, count: diagonalCount, maxPeaks: maxPeaks, limit: min(a.count, positionsInB.length))
    }

    private static func topDiagonalsSum(_ diagonals: [Int], count diagonalCount: Int, maxPeaks: Int, limit: Int) -> Int {
        if maxPeaks == 3 {
            var top0 = 0
            var top1 = 0
            var top2 = 0
            diagonals.withUnsafeBufferPointer { counts in
                let ptr = counts.baseAddress!
                var idx = 0
                while idx < diagonalCount {
                    let count = ptr[idx]
                    if count > top2 {
                        if count > top0 {
                            top2 = top1
                            top1 = top0
                            top0 = count
                        } else if count > top1 {
                            top2 = top1
                            top1 = count
                        } else {
                            top2 = count
                        }
                    }
                    idx &+= 1
                }
            }
            return min(top0 + top1 + top2, limit)
        }
        var top = [Int](repeating: 0, count: max(1, maxPeaks))
        let topLast = top.count - 1
        diagonals.withUnsafeBufferPointer { counts in
            for idx in 0..<diagonalCount {
                let count = counts[idx]
                guard count > top[topLast] else { continue }
                var k = topLast
                while k > 0 && top[k - 1] < count {
                    top[k] = top[k - 1]
                    k -= 1
                }
                top[k] = count
            }
        }
        return min(top.reduce(0, +), limit)
    }

    /// Distinct character trigrams as sorted hashes, for a cheap pre-check before `align`.
    static func trigrams(_ text: [Int]) -> [Int] {
        guard text.count >= 3 else { return [] }
        let count = text.count - 2
        var hashes = [Int](unsafeUninitializedCapacity: count) { hashes, initialized in
            text.withUnsafeBufferPointer { text in
                for i in 0..<count {
                    let pair: Int = text[i] &* 31 &+ text[i + 1]
                    hashes[i] = pair &* 31 &+ text[i + 2]
                }
            }
            initialized = count
        }
        // Runs for every incoming message: an insertion sort over the buffer
        // beats the generic sort on chat-length lists, above all in debug builds.
        if count <= 64 {
            hashes.withUnsafeMutableBufferPointer { hashes in
                for i in 1..<max(1, hashes.count) {
                    let value = hashes[i]
                    var j = i - 1
                    while j >= 0 && hashes[j] > value {
                        hashes[j + 1] = hashes[j]
                        j -= 1
                    }
                    hashes[j + 1] = value
                }
            }
        } else {
            hashes.sort()
        }
        // Drop repeats in place; sorting brought them together.
        let unique: Int = hashes.withUnsafeMutableBufferPointer { hashes in
            var unique = 0
            for i in 0..<hashes.count where unique == 0 || hashes[unique - 1] != hashes[i] {
                hashes[unique] = hashes[i]
                unique += 1
            }
            return unique
        }
        hashes.removeLast(hashes.count - unique)
        return hashes
    }

    /// Shared trigrams over the larger trigram set. Near-copies share most of
    /// theirs, unrelated texts few, so pairs below a low bar can skip the
    /// quadratic `align`. Texts too short to have trigrams always pass.
    static func trigramOverlap(_ a: [Int], _ b: [Int]) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 1 }
        var i = 0
        var j = 0
        var shared = 0
        while i < a.count && j < b.count {
            if a[i] == b[j] {
                shared += 1
                i += 1
                j += 1
            } else if a[i] < b[j] {
                i += 1
            } else {
                j += 1
            }
        }
        return Double(shared) / Double(max(a.count, b.count))
    }
}
