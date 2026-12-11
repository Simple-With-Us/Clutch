import Foundation

/// The match index behind the find bar.
///
/// The find bar used to filter the transcript inside the view body:  a
/// keystroke, a streaming reply and a redraw each read every row again.
/// The index is a plain value type that holds the answer for one needle,
/// so the thread asks once and the view only reads the result.
///
/// The index knows two things that are not rows.  A row carries the tool
/// input and the tool output the engine wrote, and the engine's plan is
/// drawn above the transcript rather than inside it.  A plan entry is a
/// match, but it is not a row, so it is never dressed up as one.
public struct ThreadFindIndex: Equatable {

    // MARK: - The parts of a row

    /// Where a match was found in a row.
    public enum Field: String, Equatable, Sendable {
        /// The words of the message.
        case text
        /// What the tool was asked to do.
        case toolInput
        /// What the tool answered.
        case toolOutput
    }

    /// One row of the transcript, as the find bar sees it.
    public struct Row: Equatable, Sendable {
        /// The id the transcript scrolls to.
        public var id: String
        /// The words of the message.
        public var text: String
        /// What the tool was asked to do.
        public var toolInput: String?
        /// What the tool answered.
        public var toolOutput: String?

        public init(id: String, text: String, toolInput: String? = nil, toolOutput: String? = nil) {
            self.id = id
            self.text = text
            self.toolInput = toolInput
            self.toolOutput = toolOutput
        }
    }

    /// One entry of the engine's plan, as the find bar sees it.
    public struct PlanEntry: Equatable, Sendable {
        /// The id of the entry.
        public var id: String
        /// The words of the entry.
        public var content: String

        public init(id: String, content: String) {
            self.id = id
            self.content = content
        }
    }

    // MARK: - The matches

    /// A match inside a row.
    public struct RowMatch: Equatable, Sendable {
        /// The row that matched.
        public var rowID: String
        /// Which part of the row matched.
        public var field: Field
        /// Where the needle was found, in the words of that part.
        public var range: NSRange
    }

    /// A match inside the plan.
    public struct PlanMatch: Equatable, Sendable {
        /// The plan entry that matched.
        public var planID: String
        /// Where the needle was found, in the words of the entry.
        public var range: NSRange
    }

    /// One hit the find bar walks through.
    public enum Hit: Equatable, Sendable {
        /// A match in a row of the transcript.
        case row(RowMatch)
        /// A match in the engine's plan.
        case plan(PlanMatch)

        /// The row the hit belongs to, when it is a row.
        public var rowID: String? {
            if case .row(let match) = self { return match.rowID }
            return nil
        }

        /// The plan entry the hit belongs to, when it is the plan.
        public var planID: String? {
            if case .plan(let match) = self { return match.planID }
            return nil
        }
    }

    // MARK: - The index

    /// The needle the index was built for.
    public let needle: String
    /// The rows that matched, in transcript order.
    public let rowMatches: [RowMatch]
    /// The plan entries that matched, in plan order.
    public let planMatches: [PlanMatch]
    /// The hits, in the order the find bar walks them.
    ///
    /// The rows come first and the plan after them, because the plan is
    /// drawn above the transcript and not inside it.
    public let hits: [Hit]

    /// Builds the index for one needle.
    ///
    /// An empty needle matches nothing:  a find bar with nothing in it
    /// is not looking for anything, and the owner is not owed a list of
    /// every row.
    public init(rows: [Row], plan: [PlanEntry], needle: String) {
        let trimmed = needle.trimmingCharacters(in: .whitespacesAndNewlines)
        self.needle = trimmed
        guard !trimmed.isEmpty else {
            self.rowMatches = []
            self.planMatches = []
            self.hits = []
            return
        }
        let rowMatches = rows.compactMap { row -> RowMatch? in
            for field in [Field.text, .toolInput, .toolOutput] {
                let words: String?
                switch field {
                case .text: words = row.text
                case .toolInput: words = row.toolInput
                case .toolOutput: words = row.toolOutput
                }
                guard let words, let range = ThreadFindIndex.range(of: trimmed, in: words) else { continue }
                return RowMatch(rowID: row.id, field: field, range: range)
            }
            return nil
        }
        let planMatches = plan.compactMap { entry -> PlanMatch? in
            guard let range = ThreadFindIndex.range(of: trimmed, in: entry.content) else { return nil }
            return PlanMatch(planID: entry.id, range: range)
        }
        self.rowMatches = rowMatches
        self.planMatches = planMatches
        self.hits = rowMatches.map { Hit.row($0) } + planMatches.map { Hit.plan($0) }
    }

    // MARK: - What the index answers

    /// How many matches there are, the rows and the plan together.
    public var matchCount: Int { rowMatches.count + planMatches.count }

    /// How many rows matched.
    public var rowMatchCount: Int { rowMatches.count }

    /// How many plan entries matched.
    public var planMatchCount: Int { planMatches.count }

    /// The ids of the rows that matched, in order.
    public var rowIDs: [String] { rowMatches.map(\.rowID) }

    /// The match in a row, when that row matched.
    public func match(forRow id: String) -> RowMatch? {
        rowMatches.first { $0.rowID == id }
    }

    /// The match in a plan entry, when that entry matched.
    public func planMatch(for id: String) -> PlanMatch? {
        planMatches.first { $0.planID == id }
    }

    // MARK: - The search itself

    /// Where the needle was found in a piece of words.
    ///
    /// The decision is the one the find bar has always made:  the words
    /// hold the needle, compared the way a reader compares it, without
    /// regard to case.  The range is found the same way, so the mark
    /// lands on the words the owner reads.
    public static func range(of needle: String, in words: String) -> NSRange? {
        guard !needle.isEmpty else { return nil }
        guard words.localizedStandardContains(needle) else { return nil }
        let found = (words as NSString).range(of: needle, options: [.caseInsensitive, .diacriticInsensitive])
        return found.location == NSNotFound ? nil : found
    }
}
