// Modified by Michael Tyson for Outpost.
// FILE: TurnGitBranchSelectorTests.swift
// Purpose: Verifies new branch creation names normalize toward the outpost/ prefix without double-prefixing.
// Layer: Unit Test
// Exports: TurnGitBranchSelectorTests
// Depends on: XCTest, Outpost

import XCTest
@testable import Outpost

final class TurnGitBranchSelectorTests: XCTestCase {
    func testNormalizesCreatedBranchNamesTowardOutpostPrefix() {
        XCTAssertEqual(outpostNormalizedCreatedBranchName("foo"), "outpost/foo")
        XCTAssertEqual(outpostNormalizedCreatedBranchName("outpost/foo"), "outpost/foo")
        XCTAssertEqual(outpostNormalizedCreatedBranchName("  foo  "), "outpost/foo")
    }

    func testNormalizesEmptyBranchNamesToEmptyString() {
        XCTAssertEqual(outpostNormalizedCreatedBranchName("   "), "")
    }

    func testCurrentBranchSelectionDisablesCheckedOutElsewhereRowsWhenWorktreePathIsMissing() {
        XCTAssertTrue(
            outpostCurrentBranchSelectionIsDisabled(
                branch: "outpost/feature-a",
                currentBranch: "main",
                gitBranchesCheckedOutElsewhere: ["outpost/feature-a"],
                gitWorktreePathsByBranch: [:],
                allowsSelectingCurrentBranch: true
            )
        )
    }

    func testCurrentBranchSelectionKeepsCheckedOutElsewhereRowsEnabledWhenWorktreePathExists() {
        XCTAssertFalse(
            outpostCurrentBranchSelectionIsDisabled(
                branch: "outpost/feature-a",
                currentBranch: "main",
                gitBranchesCheckedOutElsewhere: ["outpost/feature-a"],
                gitWorktreePathsByBranch: ["outpost/feature-a": "/tmp/remodex-feature-a"],
                allowsSelectingCurrentBranch: true
            )
        )
    }

    func testSelectableDefaultBranchReturnsNilWhenDefaultIsNotLocal() {
        XCTAssertNil(
            outpostSelectableDefaultBranch(
                defaultBranch: "main",
                availableGitBranchTargets: ["outpost/feature-a"]
            )
        )
    }

    func testSelectableDefaultBranchReturnsDefaultWhenItIsLocal() {
        XCTAssertEqual(
            outpostSelectableDefaultBranch(
                defaultBranch: "main",
                availableGitBranchTargets: ["main", "outpost/feature-a"]
            ),
            "main"
        )
    }
}
