import SwiftUI

/// One tool call in a transcript, live or replayed:  what the call was, what
/// it answered, and where it stands.  Shared by the Mac chat pane and the
/// iOS thread view so a tool looks the same on both.  (The older
/// `ToolCallCard` in Components uses UIKit colors and stays iOS-only.)
public struct ThreadToolCard: View {
    public var name: String
    public var status: String
    /// How deep the call sits under the call that made it.
    ///
    /// A tool that runs other tools is the parent of them, and the children
    /// hang under it, the way the web canvas shows them.
    public var depth: Int = 0
    /// What the tool was asked to do, as the engine wrote it.
    public var input: String?
    /// What the tool answered, as the engine wrote it.
    public var output: String?
    public var recordedAt: Date?
    public var resultAt: Date?
    public var revealDetails: Bool
    @State private var expanded = false
    @State private var showsRaw = false

    public init(
        name: String,
        status: String,
        depth: Int = 0,
        input: String? = nil,
        output: String? = nil,
        recordedAt: Date? = nil,
        resultAt: Date? = nil,
        revealDetails: Bool = false
    ) {
        self.name = name
        self.status = status
        self.depth = depth
        self.input = input
        self.output = output
        self.recordedAt = recordedAt
        self.resultAt = resultAt
        self.revealDetails = revealDetails
    }

    public var body: some View {
        // Read once per pass: header, detail, and the accessibility
        // summary all draw from the same card, and re-reading the call
        // for each re-parsed its JSON and regex-scanned its output.
        let typed = self.typed
        VStack(alignment: .leading, spacing: ClutchSpacing.base) {
            Button {
                expanded.toggle()
            } label: {
                header(typed)
            }
            .buttonStyle(.plain)
            .clutchFocusRing()
            .clutchTapTarget()
            .accessibilityLabel(accessibilitySummary(typed))
            // The tool's own name is the call's name, so a surface test can
            // ask for the exact call the engine made without reading the
            // whole transcript, and without matching a word against every
            // button in the window to find it.
            .accessibilityIdentifier("tool-call-\(name)")
            if expanded {
                detail(typed)
            }
        }
        .padding(.horizontal, ClutchSpacing.base)
        .padding(.vertical, ClutchSpacing.snug)
        // The tree: a call that ran other tools holds them under itself.
        .padding(.leading, ClutchSpacing.base + CGFloat(min(depth, 3)) * ClutchSpacing.base)
        .background(ClutchColor.surface, in: RoundedRectangle(cornerRadius: ClutchRadius.control))
        .onChange(of: revealDetails, initial: true) { _, reveal in
            if reveal {
                expanded = true
                showsRaw = true
            }
        }
    }

    /// What the call was, read into the shape the card draws.
    private var typed: TypedToolCard {
        TypedToolCard.make(name: name, status: status, input: input, output: output)
    }

    /// The body of the card.
    ///
    /// What is shown is what the engine wrote:  the file that was read, the
    /// lines that changed, the command and how it ended, the suite and how
    /// many failed.  The raw call and the raw answer are one button away
    /// for the reader who wants exactly what was written.
    @ViewBuilder
    private func detail(_ typed: TypedToolCard) -> some View {
        VStack(alignment: .leading, spacing: ClutchSpacing.snug) {
            if let recordedAt {
                LabeledContent("Recorded") { Text(recordedAt, style: .time) }
                    .font(.caption)
            }
            if let resultAt {
                LabeledContent("Result") { Text(resultAt, style: .time) }
                    .font(.caption)
            }
            switch typed.kind {
            case .fileRead:
                if let output, !output.isEmpty {
                    ClutchCodeBlock(source: output, maximumLines: 20)
                }
            case .fileEdit:
                if typed.addedLines > 0 || typed.removedLines > 0 {
                    HStack(spacing: ClutchSpacing.snug) {
                        Text("+\(typed.addedLines)")
                            .font(ClutchFont.monoMicro)
                            .foregroundStyle(.green)
                        Text("−\(typed.removedLines)")
                            .font(ClutchFont.monoMicro)
                            .foregroundStyle(.red)
                    }
                }
                if let output, !output.isEmpty {
                    ClutchCodeBlock(source: output, maximumLines: 20)
                }
            case .shell:
                if let code = typed.exitCode {
                    Text(code == 0 ? "Exit 0" : "Exit \(code)")
                        .font(ClutchFont.monoMicro)
                        .foregroundStyle(code == 0 ? Color.secondary : Color.red)
                }
                if let output, !output.isEmpty {
                    ClutchCodeBlock(source: output, maximumLines: 20)
                }
            case .test:
                if !typed.failingNames.isEmpty {
                    VStack(alignment: .leading, spacing: ClutchSpacing.hair) {
                        ForEach(typed.failingNames, id: \.self) { name in
                            Text(name)
                                .font(ClutchFont.monoMicro)
                                .foregroundStyle(.red)
                        }
                    }
                }
                if let output, !output.isEmpty {
                    ClutchCodeBlock(source: output, maximumLines: 20)
                }
            case .unknown:
                if let output, !output.isEmpty {
                    ClutchCodeBlock(source: output, maximumLines: 20)
                }
            }

            if typed.rawInput != nil || typed.rawOutput != nil {
                Button {
                    showsRaw.toggle()
                } label: {
                    Text(showsRaw ? "Hide Raw" : "Show Raw")
                        .font(ClutchFont.microStrong)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .clutchFocusRing()
                .accessibilityLabel(showsRaw ? "Hide Raw" : "Show Raw")
                .help(showsRaw ? "Hide Raw" : "Show Raw")
            }

            if showsRaw {
                VStack(alignment: .leading, spacing: ClutchSpacing.hair) {
                    if let raw = typed.rawInput, !raw.isEmpty {
                        Text(raw)
                            .font(ClutchFont.monoMicro)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let raw = typed.rawOutput, !raw.isEmpty {
                        Text(raw)
                            .font(ClutchFont.monoMicro)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(ClutchSpacing.snug)
                .background(ClutchColor.surface, in: RoundedRectangle(cornerRadius: ClutchRadius.control))
            }
        }
    }

    /// What VoiceOver reads for the header.  The label carries the tool's
    /// name and where it stands, because a bare "expand" would say nothing
    /// about which call it expands.
    private func accessibilitySummary(_ typed: TypedToolCard) -> String {
        let verb = expanded ? "Collapse Tool Details" : "Expand Tool Details"
        return "\(verb), \(typed.headline), \(statusLabel)"
    }

    private func header(_ typed: TypedToolCard) -> some View {
        HStack(alignment: .top, spacing: ClutchSpacing.snug) {
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Image(systemName: symbol)
                .font(.caption)
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: ClutchSpacing.tight) {
                Text(typed.headline)
                    .font(.subheadline.weight(.medium))
                if let detail = typed.detail {
                    Text(detail)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(statusLabel)
                .font(.caption.weight(.semibold))
                .foregroundStyle(color)
        }
        .contentShape(Rectangle())
    }

    private var symbol: String {
        ClutchStatus(toolStatus: status).symbol
    }

    private var color: Color {
        ClutchStatus(toolStatus: status).color
    }

    private var statusLabel: String {
        ClutchStatus.toolStatusLabel(forStatus: status)
    }
}

/// How deep a tool call sits under the call that made it.
///
/// The depth is worked out from the calls themselves, so a call whose parent
/// was never seen still shows, one level down, rather than disappearing.
public enum ToolCallDepth {
    /// The deepest nesting a tree shows.
    ///
    /// A tree is walked with the calls it knows, and a loop in those calls
    /// must not spin forever.
    public static let maximum = 8

    /// The depth of one call, given the parents of all the calls.
    public static func depth(of id: String?, parents: [String: String]) -> Int {
        guard let id, !id.isEmpty else { return 0 }
        var depth = 0
        var current = parents[id]
        var seen: Set<String> = [id]
        while let parent = current, !seen.contains(parent), depth < maximum {
            seen.insert(parent)
            depth += 1
            current = parents[parent]
        }
        return depth
    }
}
