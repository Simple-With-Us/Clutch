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

    // MARK: - The width the standard comparison reads

    /// The words that hold the needle only when the comparison reads
    /// the way a reader reads.
    ///
    /// A circled digit, a ligature, a micro sign, a fullwidth digit and
    /// a letter with a ring are all the same word to the standard
    /// comparison, and the find bar has always counted them.
    /// Rows whose words hold a needle in another width.
    ///
    /// Each row holds one form and nothing else, so a needle that matches
    /// one of them cannot also match another:  the comparison a reader
    /// makes folds case, diacritics and width, so a needle of "A" would
    /// also find the "a" of a longer word.
    private func widthInsensitiveRows() -> [ThreadFindIndex.Row] {
        [
            ThreadFindIndex.Row(id: "row-circled", text: "①"),
            ThreadFindIndex.Row(id: "row-ligature", text: "ﬃ"),
            ThreadFindIndex.Row(id: "row-micro", text: "µ"),
            ThreadFindIndex.Row(id: "row-ring", text: "Å"),
            ThreadFindIndex.Row(id: "row-ff", text: "ﬀ"),
            ThreadFindIndex.Row(id: "row-fullwidth", text: "２")
        ]
    }

    func testAWidthInsensitiveMatchIsStillCounted() {
        // The standard comparison says these words hold the needle, so
        // the row is a match and the count keeps it.
        let expectations: [(needle: String, row: String)] = [
            ("1", "row-circled"),
            ("ffi", "row-ligature"),
            ("μ", "row-micro"),
            ("A", "row-ring"),
            ("ff", "row-ff"),
            ("2", "row-fullwidth")
        ]
        for expectation in expectations {
            let index = ThreadFindIndex(rows: widthInsensitiveRows(), plan: [], needle: expectation.needle)
            XCTAssertEqual(
                index.rowIDs,
                [expectation.row],
                "the row holding the needle in another width was dropped from the matches"
            )
            XCTAssertEqual(index.matchCount, 1, "the row was dropped from the count")
        }
    }

    func testAWidthInsensitiveMatchIsStillNavigable() {
        // The result is walked by the find bar, so the hit has to be
        // there to walk to.
        let index = ThreadFindIndex(rows: widthInsensitiveRows(), plan: [], needle: "2")
        XCTAssertEqual(index.hits.count, 1)
        XCTAssertEqual(index.hits.first?.rowID, "row-fullwidth")
        XCTAssertNotNil(index.match(forRow: "row-fullwidth"))
    }

    func testTheRangeIsFoundWhereverTheStandardComparisonFoundTheNeedle() {
        // The comparison that says the words hold the needle and the
        // search that finds the range must agree, or a row is counted
        // on one and dropped on the other.
        let pairs: [(words: String, needle: String)] = [
            ("The ① plan", "1"),
            ("ﬃ in the plan", "ffi"),
            ("µ", "μ"),
            ("Å", "A"),
            ("ﬀ", "ff"),
            ("２", "2"),
            ("The plan", "plan"),
            ("The plan", "PLAN")
        ]
        for pair in pairs {
            XCTAssertTrue(
                pair.words.localizedStandardContains(pair.needle),
                "the fixture no longer holds: \(pair.words)"
            )
            let range = ThreadFindIndex.range(of: pair.needle, in: pair.words)
            XCTAssertNotNil(
                range,
                "the words hold the needle but no range was found: \(pair.words)"
            )
        }
    }

    func testTheRangeLandsOnRealWords() {
        // The mark lands on the words the owner reads, so the range
        // covers the words of the row and runs no further.
        let words = "The plan is written down"
        let range = ThreadFindIndex.range(of: "plan", in: words)
        XCTAssertEqual(range?.location, 4)
        XCTAssertEqual(range?.length, 4)
        XCTAssertNotNil(range)
    }

    func testTheRangeRunsNoFurtherThanTheWords() {
        // A range that runs past the words marks nothing the owner can
        // read, so it is not a mark at all.
        let pairs: [(words: String, needle: String)] = [
            ("The ① plan", "1"),
            ("ﬃ in the plan", "ffi"),
            ("µ", "μ"),
            ("Å", "A"),
            ("ﬀ", "ff"),
            ("２", "2")
        ]
        for pair in pairs {
            guard let range = ThreadFindIndex.range(of: pair.needle, in: pair.words) else {
                XCTFail("no range was found: \(pair.words)")
                continue
            }
            XCTAssertLessThanOrEqual(
                range.location + range.length,
                pair.words.utf16.count,
                "the range runs past the words: \(pair.words)"
            )
        }
    }

    // MARK: - The index the thread is holding

    @MainActor
    func testAMidThreadChangeInvalidatesTheCachedIndex() {
        // The index is kept until the thread changes under it, and a
        // change in the middle of the thread is a change under it.
        let model = SessionThreadModel(
            host: ClutchHost(name: "Fixture", origin: URL(string: "https://fixture.example")!),
            session: AcpSessionInfo(sessionId: "fixture-thread")
        )
        model.phase = .ready
        model.bubbles = [
            ThreadBubbleItem(id: "bubble-one", role: .assistant, text: "the needle is here"),
            ThreadBubbleItem(id: "bubble-two", role: .assistant, text: "nothing to see"),
            ThreadBubbleItem(id: "bubble-three", role: .assistant, text: "the tail")
        ]
        let before = model.findIndex(needle: "needle")
        XCTAssertEqual(before.rowIDs, ["bubble-one"])

        // The row that is not the last one changes:  a tool card behind
        // the reply fills in while the turn runs.
        model.bubbles[1].text = "now a needle is here too"
        let after = model.findIndex(needle: "needle")
        XCTAssertEqual(
            after.rowIDs,
            ["bubble-one", "bubble-two"],
            "the index was kept across a change in the middle of the thread"
        )
    }

    @MainActor
    func testAToolOutputChangeInvalidatesTheCachedIndex() {
        // The tool words are searched too, so a tool card that fills in
        // behind the reply is a change under the index.
        let model = SessionThreadModel(
            host: ClutchHost(name: "Fixture", origin: URL(string: "https://fixture.example")!),
            session: AcpSessionInfo(sessionId: "fixture-thread")
        )
        model.phase = .ready
        model.bubbles = [
            ThreadBubbleItem(id: "bubble-one", role: .tool, text: "Grep", toolInput: "grep the tree"),
            ThreadBubbleItem(id: "bubble-two", role: .assistant, text: "the tail")
        ]
        let before = model.findIndex(needle: "needle")
        XCTAssertTrue(before.rowIDs.isEmpty)

        model.bubbles[0].toolOutput = "the needle was found"
        let after = model.findIndex(needle: "needle")
        XCTAssertEqual(
            after.rowIDs,
            ["bubble-one"],
            "the index was kept across a tool output that changed"
        )
    }

    @MainActor
    func testAPlanChangeInvalidatesTheCachedIndex() {
        // The plan is drawn above the transcript, and the engine
        // rewrites it whole, so a plan that changes is a change under
        // the index.
        let model = SessionThreadModel(
            host: ClutchHost(name: "Fixture", origin: URL(string: "https://fixture.example")!),
            session: AcpSessionInfo(sessionId: "fixture-thread")
        )
        model.phase = .ready
        model.bubbles = [
            ThreadBubbleItem(id: "bubble-one", role: .assistant, text: "the tail")
        ]
        let before = model.findIndex(needle: "needle")
        XCTAssertEqual(before.planMatchCount, 0)

        model.plan = [AcpPlanEntry(content: "search for the needle", priority: "medium", status: "pending")]
        let after = model.findIndex(needle: "needle")
        XCTAssertEqual(
            after.planMatchCount,
            1,
            "the index was kept across a plan that changed"
        )
    }

    // MARK: - The result the find bar is on

    func testTheSelectionSurvivesATextChangeInTheMatchedRow() {
        // The words of the matched row grow while a reply streams, and
        // the result the owner chose is still that row.
        let rows = [
            ThreadFindIndex.Row(id: "row-one", text: "the needle is here"),
            ThreadFindIndex.Row(id: "row-two", text: "nothing to see")
        ]
        let index = ThreadFindIndex(rows: rows, plan: [], needle: "needle")
        var selection = ThreadFindSelection()
        selection = selection.selecting(index.hits[0], at: 0)

        let grown = ThreadFindIndex(rows: [
            ThreadFindIndex.Row(id: "row-one", text: "the needle is here and it grew"),
            ThreadFindIndex.Row(id: "row-two", text: "nothing to see")
        ], plan: [], needle: "needle")
        XCTAssertEqual(
            selection.position(in: grown.hits),
            0,
            "the selection lost the row it was on when the words of that row grew"
        )
        XCTAssertEqual(selection.hit(in: grown.hits)?.rowID, "row-one")
    }

    func testTheSelectionKeepsItsPlaceWhenTheMatchMoves() {
        // A row that starts matching ahead of the chosen one pushes the
        // chosen one along, and it is still the chosen one.
        let index = ThreadFindIndex(rows: [
            ThreadFindIndex.Row(id: "row-one", text: "the needle is here"),
            ThreadFindIndex.Row(id: "row-two", text: "nothing to see")
        ], plan: [], needle: "needle")
        var selection = ThreadFindSelection()
        selection = selection.selecting(index.hits[0], at: 0)

        let moved = ThreadFindIndex(rows: [
            ThreadFindIndex.Row(id: "row-zero", text: "a needle ahead of it"),
            ThreadFindIndex.Row(id: "row-one", text: "the needle is here")
        ], plan: [], needle: "needle")
        XCTAssertEqual(selection.position(in: moved.hits), 1)
        XCTAssertEqual(selection.hit(in: moved.hits)?.rowID, "row-one")
    }

    func testTheWalkCarriesOnFromWhereTheSelectionWas() {
        // A chosen result that is gone leaves the walk where it was,
        // rather than starting again at the ends.
        let index = ThreadFindIndex(rows: [
            ThreadFindIndex.Row(id: "row-one", text: "the needle is here"),
            ThreadFindIndex.Row(id: "row-two", text: "a needle here too"),
            ThreadFindIndex.Row(id: "row-three", text: "and a needle here")
        ], plan: [], needle: "needle")
        var selection = ThreadFindSelection()
        selection = selection.selecting(index.hits[1], at: 1)

        // The chosen row is gone and another row has taken its place.
        let gone = ThreadFindIndex(rows: [
            ThreadFindIndex.Row(id: "row-one", text: "the needle is here"),
            ThreadFindIndex.Row(id: "row-new", text: "a fresh needle here"),
            ThreadFindIndex.Row(id: "row-three", text: "and a needle here")
        ], plan: [], needle: "needle")
        let moved = selection.moved(by: 1, in: gone.hits)
        XCTAssertEqual(
            moved.hit(in: gone.hits)?.rowID,
            "row-three",
            "the walk restarted at the ends instead of carrying on from where it was"
        )
    }

    func testTheCounterKeepsThePlaceOfAGoneResult() {
        // The counter shows the place the chosen result held, so it does
        // not jump back to the first result either.
        let index = ThreadFindIndex(rows: [
            ThreadFindIndex.Row(id: "row-one", text: "the needle is here"),
            ThreadFindIndex.Row(id: "row-two", text: "a needle here too"),
            ThreadFindIndex.Row(id: "row-three", text: "and a needle here")
        ], plan: [], needle: "needle")
        var selection = ThreadFindSelection()
        selection = selection.selecting(index.hits[1], at: 1)

        let gone = ThreadFindIndex(rows: [
            ThreadFindIndex.Row(id: "row-one", text: "the needle is here"),
            ThreadFindIndex.Row(id: "row-new", text: "a fresh needle here"),
            ThreadFindIndex.Row(id: "row-three", text: "and a needle here")
        ], plan: [], needle: "needle")
        XCTAssertEqual(selection.position(in: gone.hits), 1)
    }

    func testTheWalkStartsAtTheEndsWhenNothingIsChosen() {
        let index = ThreadFindIndex(rows: [
            ThreadFindIndex.Row(id: "row-one", text: "the needle is here"),
            ThreadFindIndex.Row(id: "row-two", text: "a needle here too")
        ], plan: [], needle: "needle")
        let selection = ThreadFindSelection()
        XCTAssertEqual(selection.moved(by: 1, in: index.hits).hit(in: index.hits)?.rowID, "row-one")
        XCTAssertEqual(selection.moved(by: -1, in: index.hits).hit(in: index.hits)?.rowID, "row-two")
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
