// Modified by Michael Tyson for Outpost.
// FILE: TurnFileChangeSummaryParserTests.swift
// Purpose: Verifies file-change parsing deduplicates repeated file entries and exposes stable dedupe keys.
// Layer: Unit Test
// Exports: TurnFileChangeSummaryParserTests
// Depends on: XCTest, Outpost

import XCTest
@testable import Outpost

final class TurnFileChangeSummaryParserTests: XCTestCase {
    func testPathsWithSpacesKeepTheirFilenameAndTotals() {
        let path = "Docs/Example Project/System Architecture.md"
        for source in [
            "Edited \(path) +5 -0",
            "\(path) +5 −0",
            "Path: \(path)\nKind: update\nTotals: +5 -0",
        ] {
            let entries = TurnFileChangeSummaryParser.parse(from: source)?.entries
            XCTAssertEqual(entries?.map(\.path), [path])
            XCTAssertEqual(entries?.first?.additions, 5)
        }
        XCTAssertEqual(FileChangePathIdentity.destinationPath(inGitHeader: "diff --git a/\(path) b/\(path)"), "b/\(path)")
    }

    func testParseConsolidatesRepeatedEntriesForSamePath() {
        let source = """
        Edited orchestrator-config-v1.example.json +2 -0
        Edited orchestrator-config-v1.example.json +2 -0
        """

        let summary = TurnFileChangeSummaryParser.parse(from: source)

        XCTAssertEqual(summary?.entries.count, 1)
        XCTAssertEqual(summary?.entries.first?.path, "orchestrator-config-v1.example.json")
        XCTAssertEqual(summary?.entries.first?.additions, 4)
        XCTAssertEqual(summary?.entries.first?.deletions, 0)
    }

    func testDedupeKeyIgnoresStatusOnlyDifferences() {
        let streaming = """
        Status: inProgress

        Path: Sources/App.swift
        Kind: update
        Totals: +2 -1
        """

        let completed = """
        Status: completed

        Path: Sources/App.swift
        Kind: update
        Totals: +2 -1
        """

        XCTAssertEqual(
            TurnFileChangeSummaryParser.dedupeKey(from: streaming),
            TurnFileChangeSummaryParser.dedupeKey(from: completed)
        )
    }
}
