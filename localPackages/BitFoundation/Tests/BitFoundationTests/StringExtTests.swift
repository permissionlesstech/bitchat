//
// StringExtTests.swift
// BitFoundationTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Testing
import Foundation
import BitFoundation

struct StringExtTests {
    @Test func trimmed_matchesFoundationOnASCIIAndUnicodeEdgeCases() {
        let samples = [
            "",
            " ",
            "   \t\n\r\u{000B}\u{000C}  ",
            "alice",
            "  alice  ",
            "\r\nalice\t ",
            "a b c",
            "  a b c  ",
            "café",
            "  café  ",
            "e\u{0301}",
            "  e\u{0301}  ",
            "\u{0301}e",
            "\u{00A0}alice\u{00A0}",
            "\u{2003}alice\u{0085}",
            "\u{200B}alice\u{200B}",
            "\u{0000}alice\u{007F}",
            "  a\u{0000}b  "
        ]

        for sample in samples {
            let expected = sample.trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(sample.trimmed == expected, "String.trimmed mismatch for \(sample.debugDescription)")

            let sub = sample.dropFirst(0)
            #expect(sub.trimmed == expected, "Substring.trimmed mismatch for \(sample.debugDescription)")

            let expectedNonEmpty: String? = expected.isEmpty ? nil : expected
            #expect(sample.trimmedOrNilIfEmpty == expectedNonEmpty)
            #expect(sub.trimmedOrNilIfEmpty == expectedNonEmpty)
        }
    }

    @Test func trimmed_handlesSubstringSlices() {
        let raw = "xx  hello world \t yy"
        let slice = raw.dropFirst(2).dropLast(2)
        #expect(slice.trimmed == "hello world")
        #expect(slice.trimmedOrNilIfEmpty == "hello world")
    }
}
