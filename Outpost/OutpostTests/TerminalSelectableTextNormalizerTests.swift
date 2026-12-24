// Modified by Michael Tyson for Outpost.
// FILE: TerminalSelectableTextNormalizerTests.swift
// Purpose: Verifies selectable terminal text cleanup preserves visible grid content.
// Layer: Unit Test
// Exports: TerminalSelectableTextNormalizerTests
// Depends on: XCTest, Outpost

import XCTest
@testable import Outpost

final class TerminalSelectableTextNormalizerTests: XCTestCase {
    func testPreservesLeadingIndentationOnFirstContentLine() {
        let normalized = TerminalSelectableTextNormalizer.normalizedText(
            fromLines: ["", "    indented command   ", ""]
        )

        XCTAssertEqual(normalized, "    indented command")
    }

    func testDropsOnlyEmptyEdgeRows() {
        let normalized = TerminalSelectableTextNormalizer.normalizedText(
            fromLines: ["", "first", "", "third", ""]
        )

        XCTAssertEqual(normalized, "first\n\nthird")
    }

    func testKeepsVisualRowBreaksFromWrappedTerminalRows() {
        let normalized = TerminalSelectableTextNormalizer.normalizedText(
            fromLines: ["long output part one", "part two   "]
        )

        XCTAssertEqual(normalized, "long output part one\npart two")
    }
}
