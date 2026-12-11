import SwiftUI

/// Parsed markdown, kept across body passes.
///
/// A transcript re-renders for reasons that have nothing to do with its
/// text — a hover, a ticking count, a sibling row streaming — and every
/// visible history row used to re-split its fences and rebuild its
/// attributed string on each pass.  The parse is a pure function of the
/// string, so the string itself is the key; NSCache bounds the memory and
/// drops the lot under pressure, which is the right failure for a cache.
private enum ClutchMarkdownCache {
    private final class CachedBlocks {
        let value: MarkdownBlocks
        init(_ value: MarkdownBlocks) { self.value = value }
    }

    private final class CachedProse {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private static let blocksCache: NSCache<NSString, CachedBlocks> = {
        let cache = NSCache<NSString, CachedBlocks>()
        cache.countLimit = 256
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    private static let proseCache: NSCache<NSString, CachedProse> = {
        let cache = NSCache<NSString, CachedProse>()
        cache.countLimit = 512
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    static func blocks(for text: String) -> MarkdownBlocks {
        let key = text as NSString
        if let cached = blocksCache.object(forKey: key) { return cached.value }
        let parsed = MarkdownBlocks.parse(text)
        blocksCache.setObject(CachedBlocks(parsed), forKey: key, cost: text.utf16.count * 2)
        return parsed
    }

    static func prose(for source: String) -> AttributedString {
        let key = source as NSString
        if let cached = proseCache.object(forKey: key) { return cached.value }
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .inlineOnlyPreservingWhitespace
        let parsed = (try? AttributedString(markdown: source, options: options))
            ?? AttributedString(source)
        proseCache.setObject(CachedProse(parsed), forKey: key, cost: source.utf16.count * 2)
        return parsed
    }
}

/// Markdown in a transcript.
///
/// The prose keeps its inline markdown and the fenced code is drawn as
/// code, in a monospaced block with a copy button.  A coding client that
/// renders literal triple backticks is a credibility problem, not a polish
/// problem.
public struct ClutchMarkdownText: View {
    /// The markdown to draw.
    public var text: String
    /// The font the prose is drawn in.
    public var font: Font
    /// The colour the prose is drawn in.
    public var color: Color
    /// Whether the text claims the full offered width (transcript rows)
    /// or hugs its contents (chat bubbles).
    public var expandsHorizontally: Bool
    /// The words to mark inside the text, when the find bar is looking
    /// for them.
    ///
    /// The markdown is parsed first and the mark is applied to the words
    /// the parse produced, so the mark lands on what the owner reads and
    /// not on the markup around it.
    public var highlightNeedle: String?

    public init(
        text: String,
        font: Font = ClutchFont.footnote,
        color: Color = .primary,
        expandsHorizontally: Bool = true,
        highlightNeedle: String? = nil
    ) {
        self.text = text
        self.font = font
        self.color = color
        self.expandsHorizontally = expandsHorizontally
        self.highlightNeedle = highlightNeedle
    }

    /// The words a screen reader reads for this markdown.
    ///
    /// The prose is drawn with its inline markdown interpreted, so the
    /// words on the screen are the words a reader hears, and not the
    /// markup around them.  Fenced code is read as it was written.
    public static func spokenText(for source: String) -> String {
        ClutchMarkdownCache.blocks(for: source).blocks.map { block in
            switch block {
            case .prose(let prose):
                return String(ClutchMarkdownCache.prose(for: prose).characters)
            case .code(_, let code):
                return code
            }
        }.joined(separator: "\n")
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: ClutchSpacing.snug) {
            ForEach(Array(blocks.blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .prose(let source):
                    Text(prose(source))
                        .font(font)
                        .foregroundStyle(color)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                case .code(let language, let source):
                    ClutchCodeBlock(language: language, source: source)
                }
            }
        }
        .frame(maxWidth: expandsHorizontally ? .infinity : nil, alignment: .leading)
    }

    /// The parts of the text.
    private var blocks: MarkdownBlocks {
        ClutchMarkdownCache.blocks(for: text)
    }

    /// The prose, with its inline markdown read.
    ///
    /// The code is already out of the text by now, so only the inline
    /// syntax is interpreted:  a line that starts with a hash in the middle
    /// of a sentence is still a sentence.
    private func prose(_ source: String) -> AttributedString {
        let parsed = ClutchMarkdownCache.prose(for: source)
        guard let needle = highlightNeedle, !needle.isEmpty else { return parsed }
        return ThreadFindHighlight.mark(needle, in: parsed)
    }
}

/// A fenced block of code, with a copy button.
public struct ClutchCodeBlock: View {
    /// The language the block was tagged with.
    public var language: String?
    /// The code.
    public var source: String
    /// How many lines are drawn before the block folds away.
    public var maximumLines: Int

    @State private var copied = false
    @State private var showsAll = false

    public init(language: String? = nil, source: String, maximumLines: Int = 12) {
        self.language = language
        self.source = source
        self.maximumLines = maximumLines
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: ClutchSpacing.hair) {
            HStack(spacing: ClutchSpacing.tight) {
                if let language, !language.isEmpty {
                    Text(language)
                        .font(ClutchFont.microStrong)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button {
                    copy()
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(ClutchFont.microStrong)
                        .foregroundStyle(copied ? ClutchColor.success : Color.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .clutchFocusRing()
                .clutchTapTarget()
                .accessibilityLabel(copied ? "Copied" : "Copy Code")
                .help(copied ? "Copied" : "Copy Code")
            }
            Text(shown)
                .font(ClutchFont.monoMicro)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(ClutchSpacing.snug)
                .background(ClutchColor.surface, in: RoundedRectangle(cornerRadius: ClutchRadius.control))
            if isFolded {
                Button {
                    showsAll.toggle()
                } label: {
                    Text(showsAll ? "Show Less" : "Show All")
                        .font(ClutchFont.microStrong)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .clutchFocusRing()
                .accessibilityLabel(showsAll ? "Show Less" : "Show All")
            }
        }
    }

    /// The lines that are drawn.
    private var shown: String {
        guard isFolded, !showsAll else { return source }
        let lines = source.components(separatedBy: .newlines)
        return lines.prefix(maximumLines).joined(separator: "\n")
    }

    /// Whether the block has more to show than it shows.
    private var isFolded: Bool {
        source.components(separatedBy: .newlines).count > maximumLines
    }

    private func copy() {
        #if os(iOS)
        UIPasteboard.general.string = source
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(source, forType: .string)
        #endif
        copied = true
        Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            copied = false
        }
    }
}

/// The mark that shows where the find bar found the words.
///
/// The mark is applied to text that was already parsed, so it lands on
/// the words the owner reads and not on the markup around them.  Every
/// place the needle appears is marked, because a row that matched is a
/// row the owner is looking for wherever the words fall.
enum ThreadFindHighlight {
    /// The colour the match is marked with.
    static let color = ClutchColor.accentWash

    /// The text, with every place the needle appears marked.
    static func mark(_ needle: String, in text: AttributedString) -> AttributedString {
        guard !needle.isEmpty else { return text }
        var marked = text
        let plain = String(marked.characters)
        let ns = plain as NSString
        var search = NSRange(location: 0, length: ns.length)
        while search.length > 0 {
            let found = ns.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: search)
            guard found.location != NSNotFound else { break }
            guard let range = Range(found, in: plain),
                  let lower = AttributedString.Index(range.lowerBound, within: marked),
                  let upper = AttributedString.Index(range.upperBound, within: marked) else { break }
            var slice = marked[lower..<upper]
            slice.backgroundColor = color
            marked[lower..<upper] = slice
            let next = found.location + found.length
            search = NSRange(location: next, length: ns.length - next)
        }
        return marked
    }
}
