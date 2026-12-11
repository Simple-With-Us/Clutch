import XCTest
import Foundation
@testable import Clutch

/// D6: find that navigates.
///
/// The find bar used to filter the transcript inside the view body, so
/// the match order was rebuilt on every redraw, and the plan was not in
/// the search at all.  The index is a plain value type, so what it does
/// is read here rather than on a device.
final class ThreadFindIndexTests: XCTestCase {

    // MARK: - The thread the index is asked about

    /// Three rows, the way the transcript holds them.
    private func transcriptRows() -> [ThreadFindIndex.Row] {
        [
            ThreadFindIndex.Row(id: "row-one", text: "The plan is written down"),
            ThreadFindIndex.Row(id: "row-two", text: "Nothing to see there"),
            ThreadFindIndex.Row(id: "row-three", text: "A third thing")
        ]
    }

    /// One tool row, with the input and the output the engine wrote.
    private func toolRows() -> [ThreadFindIndex.Row] {
        [
            ThreadFindIndex.Row(
                id: "tool-row",
                text: "Grep",
                toolInput: "grep the needle",
                toolOutput: "the needle was found twice"
            )
        ]
    }

    /// The plan, as the engine last reported it.
    private func planEntries() -> [ThreadFindIndex.PlanEntry] {
        [
            ThreadFindIndex.PlanEntry(id: "step-1", content: "Read the tree"),
            ThreadFindIndex.PlanEntry(id: "step-2", content: "Write the plan")
        ]
    }

    // MARK: - The match order

    func testTheRowsMatchInTranscriptOrder() {
        let index = ThreadFindIndex(rows: transcriptRows(), plan: [], needle: "the")
        XCTAssertEqual(index.rowIDs, ["row-one", "row-two"])
    }

    func testAMatchIsFoundWithoutRegardToCase() {
        let index = ThreadFindIndex(rows: transcriptRows(), plan: [], needle: "THE PLAN")
        XCTAssertEqual(index.rowIDs, ["row-one"])
    }

    func testTheRangePointsAtTheWordsThatMatched() {
        let index = ThreadFindIndex(rows: transcriptRows(), plan: [], needle: "plan")
        let match = index.match(forRow: "row-one")
        XCTAssertEqual(match?.field, .text)
        XCTAssertEqual(match?.range.location, 4)
        XCTAssertEqual(match?.range.length, 4)
    }

    func testARowThatDidNotMatchHasNoMatch() {
        let index = ThreadFindIndex(rows: transcriptRows(), plan: [], needle: "plan")
        XCTAssertNil(index.match(forRow: "row-two"))
    }

    // MARK: - The tool input and the tool output

    func testTheToolInputIsSearched() {
        let index = ThreadFindIndex(rows: toolRows(), plan: [], needle: "grep the")
        XCTAssertEqual(index.rowIDs, ["tool-row"])
        XCTAssertEqual(index.match(forRow: "tool-row")?.field, .toolInput)
    }

    func testTheToolOutputIsSearched() {
        let index = ThreadFindIndex(rows: toolRows(), plan: [], needle: "found twice")
        XCTAssertEqual(index.rowIDs, ["tool-row"])
        XCTAssertEqual(index.match(forRow: "tool-row")?.field, .toolOutput)
    }

    func testTheWordsOfTheRowAreSearchedBeforeTheToolWords() {
        // The row's own text comes first, so a mark lands on the words
        // the owner reads before the words the card holds.
        let index = ThreadFindIndex(rows: toolRows(), plan: [], needle: "grep")
        XCTAssertEqual(index.match(forRow: "tool-row")?.field, .text)
    }

    // MARK: - The plan

    func testThePlanEntriesAreSearched() {
        let index = ThreadFindIndex(rows: [], plan: planEntries(), needle: "read the tree")
        XCTAssertEqual(index.planMatchCount, 1)
        XCTAssertEqual(index.planMatches.first?.planID, "step-1")
    }

    func testAPlanMatchIsNotARow() {
        // The plan is drawn above the transcript and is not a row of it,
        // so a match in it is never dressed up as one.
        let index = ThreadFindIndex(rows: transcriptRows(), plan: planEntries(), needle: "write the plan")
        XCTAssertTrue(index.rowIDs.isEmpty)
        XCTAssertEqual(index.planMatchCount, 1)
        XCTAssertEqual(index.matchCount, 1)
    }

    func testTheRowsComeBeforeThePlanInTheHits() {
        let index = ThreadFindIndex(rows: transcriptRows(), plan: planEntries(), needle: "the")
        XCTAssertEqual(index.hits.count, index.matchCount)
        XCTAssertEqual(index.hits.first?.rowID, "row-one")
        XCTAssertNotNil(index.hits.last?.planID)
        XCTAssertNil(index.hits.last?.rowID)
    }

    // MARK: - The empty needle and the needle that finds nothing

    func testAnEmptyNeedleMatchesNothing() {
        let index = ThreadFindIndex(rows: transcriptRows(), plan: planEntries(), needle: "")
        XCTAssertTrue(index.rowMatches.isEmpty)
        XCTAssertTrue(index.planMatches.isEmpty)
        XCTAssertTrue(index.hits.isEmpty)
        XCTAssertEqual(index.matchCount, 0)
    }

    func testANeedleOfOnlySpacesMatchesNothing() {
        // A find bar with nothing but spaces in it is not looking for
        // anything, and the owner is not owed every row.
        let index = ThreadFindIndex(rows: transcriptRows(), plan: planEntries(), needle: "   ")
        XCTAssertEqual(index.matchCount, 0)
    }

    func testANeedleThatFindsNothingMatchesNothing() {
        let index = ThreadFindIndex(rows: transcriptRows(), plan: planEntries(), needle: "a needle that is not there")
        XCTAssertTrue(index.hits.isEmpty)
        XCTAssertEqual(index.matchCount, 0)
    }

    // MARK: - The count

    func testTheCountCountsTheRowsAndThePlanTogether() {
        let index = ThreadFindIndex(rows: transcriptRows(), plan: planEntries(), needle: "the")
        XCTAssertEqual(index.rowMatchCount, 2)
        XCTAssertEqual(index.planMatchCount, 2)
        XCTAssertEqual(index.matchCount, 4)
    }

    func testTheCountIsZeroWhenNothingMatched() {
        let index = ThreadFindIndex(rows: transcriptRows(), plan: planEntries(), needle: "nothing at all")
        XCTAssertEqual(index.matchCount, 0)
    }

    // MARK: - The find bar itself

    func testTheFindBarCarriesItsKeyboardShortcuts() throws {
        // The shortcuts live in the view, and the view is what the
        // hardware keyboard talks to, so they are read from the source.
        let source = try threadViewSource()
        XCTAssertTrue(
            source.contains("keyboardShortcut(\"f\", modifiers: .command)"),
            "the find key is not bound on the iOS thread view"
        )
        XCTAssertTrue(
            source.contains("keyboardShortcut(\"g\", modifiers: .command)"),
            "the next match key is not bound on the iOS thread view"
        )
        XCTAssertTrue(
            source.contains("keyboardShortcut(\"g\", modifiers: [.command, .shift])"),
            "the previous match key is not bound on the iOS thread view"
        )
        XCTAssertTrue(
            source.contains("keyboardShortcut(.escape)"),
            "the escape key is not bound on the iOS thread view"
        )
    }

    func testTheViewAsksTheModelForItsMatches() throws {
        // The matching moved out of the view body, so the view asks the
        // model and reads the answer.
        let source = try threadViewSource()
        XCTAssertTrue(
            source.contains("model.findIndex(needle: findText)"),
            "the view does not ask the model for its matches"
        )
        XCTAssertFalse(
            source.contains("private var matchOrder"),
            "the view still filters the transcript itself"
        )
    }

    /// The thread view's own source, so the test can read the file it
    /// checks.
    ///
    /// The tree is found from the path this file was compiled from, the
    /// same way the banner gate finds it, and a tree that is not there
    /// fails the test rather than passing it quietly.
    private func threadViewSource() throws -> String {
        let testsFolder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let file = testsFolder
            .deletingLastPathComponent()
            .appendingPathComponent("App/Views/SessionThreadView.swift")
        let data = try XCTUnwrap(
            FileManager.default.contents(atPath: file.path),
            "the thread view source is not reachable from the test bundle"
        )
        return String(decoding: data, as: UTF8.self)
    }
}
