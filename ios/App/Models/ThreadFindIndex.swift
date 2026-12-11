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

        /// The identity of the hit:  the row it belongs to, or the plan
        /// entry it belongs to.
        ///
        /// The identity is what the find bar keeps while the thread
        /// moves under it:  the same row, matched somewhere else in its
        /// words, is still the same result.
        public var id: HitID {
            switch self {
            case .row(let match): return .row(match.rowID)
            case .plan(let match): return .plan(match.planID)
            }
        }
    }

    /// The name of a hit:  the row it belongs to, or the plan entry it
    /// belongs to.
    ///
    /// A row and a plan entry are told apart by their kind, so a row
    /// and a plan entry that share a name are still two results.
    public enum HitID: Hashable, Sendable {
        /// A row of the transcript.
        case row(String)
        /// An entry of the engine's plan.
        case plan(String)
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
    /// regard to case, diacritics or width.  The range is found the same
    /// way, so the mark lands on the words the owner reads, and a row is
    /// never dropped from the count because a narrower search disagreed
    /// with the comparison that found it.
    public static func range(of needle: String, in words: String) -> NSRange? {
        guard !needle.isEmpty else { return nil }
        guard words.localizedStandardContains(needle) else { return nil }
        if let standard = words.localizedStandardRange(of: needle) {
            return NSRange(standard, in: words)
        }
        // The comparison says the words hold the needle even though no
        // range could be pointed at it, so the row still counts:  an
        // empty range keeps it in the count instead of dropping it.
        return NSRange(location: 0, length: 0)
    }

    /// Every place the needle appears in a piece of words.
    ///
    /// The ranges are found the way a reader compares words:  without
    /// regard to case, diacritics or width.  The find bar counts a row
    /// when this returns anything, and the mark is drawn over the same
    /// ranges, so a hit the bar reports is a hit the transcript marks.
    ///
    /// The first place is found the way the find bar has always found
    /// it, so the mark lands where the bar says the hit is.  Every other
    /// place is found with the same reader's comparison, so a needle
    /// that matches in another width is marked as well as counted.
    public static func ranges(of needle: String, in words: String) -> [NSRange] {
        guard !needle.isEmpty else { return [] }
        guard words.localizedStandardContains(needle) else { return [] }
        var found: [NSRange] = []
        if let standard = words.localizedStandardRange(of: needle) {
            found.append(NSRange(standard, in: words))
        }
        let ns = words as NSString
        var search = NSRange(location: 0, length: ns.length)
        while search.length > 0 {
            let hit = ns.range(
                of: needle,
                options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                range: search,
                locale: .current
            )
            guard hit.location != NSNotFound else { break }
            if !found.contains(where: { $0.location == hit.location }) {
                found.append(hit)
            }
            let next = hit.location + hit.length
            guard next < ns.length else { break }
            search = NSRange(location: next, length: ns.length - next)
        }
        if found.isEmpty {
            // The comparison says the words hold the needle even though
            // no range could be pointed at it, so the row still counts:
            // an empty range keeps it in the count instead of dropping
            // it.
            found.append(NSRange(location: 0, length: 0))
        }
        return found
    }
}

// MARK: - Where the find bar is

/// The result the find bar is on, kept by identity.
///
/// The words of a row change while a reply streams, and a tool card can
/// change which part of it holds the needle, so a match is not a stable
/// thing to keep:  the same row, matched somewhere else in its words,
/// is still the result the owner chose.  The selection therefore keeps
/// the identity of the row or the plan entry and finds its place among
/// the hits again every time the hits change.
public struct ThreadFindSelection: Equatable, Sendable {
    /// The identity of the selected result.
    public private(set) var id: ThreadFindIndex.HitID?
    /// Where the selected result sat when it was chosen.
    ///
    /// It is the anchor for a result that is gone from the hits, so the
    /// find bar lands on the nearest place it can rather than at the
    /// ends of the list.
    public private(set) var position: Int

    public init() {
        self.id = nil
        self.position = 0
    }

    private init(id: ThreadFindIndex.HitID?, position: Int) {
        self.id = id
        self.position = position
    }

    /// The selection on a given result.
    public func selecting(_ hit: ThreadFindIndex.Hit, at position: Int) -> ThreadFindSelection {
        ThreadFindSelection(id: hit.id, position: position)
    }

    /// The selection with nothing chosen.
    public func cleared() -> ThreadFindSelection {
        ThreadFindSelection()
    }

    /// Where the selection is among the hits, by identity.
    ///
    /// A result that is still there is found by its identity, so a row
    /// whose words grew keeps its place.  A result that is gone leaves
    /// the selection on the nearest place it can, rather than jumping
    /// back to the first or the last.
    public func position(in hits: [ThreadFindIndex.Hit]) -> Int? {
        guard !hits.isEmpty else { return nil }
        if let id, let index = hits.firstIndex(where: { $0.id == id }) {
            return index
        }
        guard id != nil else { return nil }
        return min(max(position, 0), hits.count - 1)
    }

    /// The result the selection is on, among the hits now.
    public func hit(in hits: [ThreadFindIndex.Hit]) -> ThreadFindIndex.Hit? {
        guard let index = position(in: hits) else { return nil }
        return hits[index]
    }

    /// The selection brought back in line with a changed list of hits.
    ///
    /// A result that is still there keeps its identity and its new
    /// place.  A result that is gone keeps the place it held, so the
    /// counter and the walk carry on from there instead of starting
    /// again at the ends.  Nothing chosen yet takes the first result.
    public func reconciled(with hits: [ThreadFindIndex.Hit]) -> ThreadFindSelection {
        guard let id else {
            guard let first = hits.first else { return self }
            return selecting(first, at: 0)
        }
        guard let index = hits.firstIndex(where: { $0.id == id }) else { return self }
        return anchored(at: index)
    }

    /// The selection kept, but with its place moved.
    ///
    /// The identity is what the find bar keeps, and the place is only
    /// the anchor for a result that is gone, so it is refreshed when
    /// the hits change under the selection.
    public func anchored(at position: Int) -> ThreadFindSelection {
        ThreadFindSelection(id: id, position: position)
    }

    /// The selection moved by so many results, wrapping around.
    public func moved(by offset: Int, in hits: [ThreadFindIndex.Hit]) -> ThreadFindSelection {
        guard !hits.isEmpty else { return self }
        guard let current = position(in: hits) else {
            // Nothing is chosen yet:  the walk starts at the end the
            // owner asked for.
            let index = offset < 0 ? hits.count - 1 : 0
            return selecting(hits[index], at: index)
        }
        let next = (current + offset + hits.count) % hits.count
        return selecting(hits[next], at: next)
    }
}
