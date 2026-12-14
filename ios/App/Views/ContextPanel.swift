import SwiftUI

/// The per-session context panel: how full the window is, as a percent,
/// a stacked bar, and the parts it splits into.  It shows only what the
/// engine reported; a thread whose engine named no window shows nothing.
public struct ContextPanel: View {
    public var breakdown: ContextBreakdown

    public init(breakdown: ContextBreakdown) {
        self.breakdown = breakdown
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: ClutchSpacing.snug) {
            HStack(spacing: 5) {
                Text("Context")
                    .font(ClutchFont.captionStrong)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(String(format: "%.0f%% · %@ / %@", breakdown.usedPercent, AcpSessionUsage.compact(breakdown.usedTokens), AcpSessionUsage.compact(breakdown.window)))
                    .font(ClutchFont.monoMicro)
                    .foregroundStyle(.secondary)
            }
            ContextStackedBar(breakdown: breakdown)
            ForEach(breakdown.segments) { segment in
                HStack(spacing: 5) {
                    Circle()
                        .fill(Self.color(for: segment.kind))
                        .frame(width: 7, height: 7)
                    Text(segment.kind.label)
                        .font(ClutchFont.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text(AcpSessionUsage.compact(segment.tokens))
                        .font(ClutchFont.monoMicro)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    static func color(for kind: ContextSegmentKind) -> Color {
        switch kind {
        case .input: return ClutchColor.accent
        case .cached: return ClutchColor.info
        case .output: return ClutchColor.success
        case .free: return ClutchColor.surface
        }
    }
}

/// The stacked bar itself: one slice per segment, sized by its share of
/// the window, over the sunken surface the free room reads as.
public struct ContextStackedBar: View {
    public var breakdown: ContextBreakdown

    public init(breakdown: ContextBreakdown) {
        self.breakdown = breakdown
    }

    public var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                ForEach(breakdown.segments.filter { $0.kind != .free }) { segment in
                    Rectangle()
                        .fill(ContextPanel.color(for: segment.kind))
                        .frame(width: max(0, geometry.size.width * breakdown.fraction(of: segment.kind)))
                }
                Spacer(minLength: 0)
            }
        }
        .frame(height: 8)
        .background(ClutchColor.surfaceSunken)
        .clipShape(RoundedRectangle(cornerRadius: ClutchRadius.chip))
        .accessibilityLabel("Context \(Int(breakdown.usedPercent.rounded())) percent used")
    }
}

struct ClutchExecutionSummary: View {
    var host: String
    var engine: String
    var model: String
    var status: String? = nil

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: ClutchSpacing.snug) {
                Label(host, systemImage: "desktopcomputer")
                Text(engine)
                Text(model)
                if let status {
                    Text(status)
                        .foregroundStyle(.tint)
                }
            }
            VStack(alignment: .leading, spacing: ClutchSpacing.hair) {
                Label(host, systemImage: "desktopcomputer")
                Text("\(engine) · \(model)")
                if let status {
                    Text(status)
                        .foregroundStyle(.tint)
                }
            }
        }
        .font(ClutchFont.caption)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(([host, engine, model] + [status].compactMap { $0 }).joined(separator: ", "))
        .accessibilityIdentifier("clutch-execution-summary")
    }
}

struct ClutchTurnMetricsDisclosure: View {
    var metrics: AcpTurnMetrics

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: ClutchSpacing.tight) {
                if let model = metrics.model {
                    detail("Model", model)
                }
                if let provider = metrics.provider {
                    detail("Provider", provider)
                }
                if let setup = metrics.setupMs {
                    detail("Setup And Queue", duration(setup))
                }
                if let elapsed = metrics.elapsedMs {
                    detail("Execution", duration(elapsed))
                }
                if let firstText = metrics.firstVisibleTextMs {
                    detail("First Visible Text", duration(firstText))
                }
                if metrics.toolCount > 0 {
                    detail("Tool Calls", metrics.toolCount.formatted())
                    if let active = metrics.toolActiveMs {
                        detail("Tool Activity", duration(active))
                    }
                }
                if metrics.approvalCount > 0 {
                    detail("Approval Requests", metrics.approvalCount.formatted())
                    if let wait = metrics.approvalWaitMs {
                        detail("Approval Wait", duration(wait))
                    }
                }
                if let input = metrics.inputTokens {
                    detail("Input Tokens", input.formatted())
                }
                if let output = metrics.outputTokens {
                    detail("Output Tokens", output.formatted())
                }
                if let rate = metrics.validOutputTokensPerSecond {
                    detail("Output Rate", "\(rate.formatted(.number.precision(.fractionLength(0...1)))) tokens/s")
                }
                if metrics.inputTokens == nil, metrics.outputTokens == nil {
                    Text("Turn Token Counts Unavailable")
                        .foregroundStyle(.secondary)
                } else if metrics.usageProvenance == "estimated" {
                    Text("Estimated Token Counts")
                        .foregroundStyle(.secondary)
                }
            }
            .font(ClutchFont.caption)
            .padding(.vertical, ClutchSpacing.tight)
        } label: {
            Label(metrics.elapsedMs.map { "Turn Details · \(duration($0))" } ?? "Turn Details", systemImage: "chart.bar.xaxis")
                .font(ClutchFont.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("clutch-turn-metrics")
    }

    private func detail(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: ClutchSpacing.tight) {
            Text(label)
                .foregroundStyle(.secondary)
            Spacer(minLength: ClutchSpacing.tight)
            Text(value)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }

    private func duration(_ milliseconds: Int) -> String {
        if milliseconds < 1_000 {
            return "\(milliseconds.formatted()) ms"
        }
        let seconds = Double(milliseconds) / 1_000
        return "\(seconds.formatted(.number.precision(.fractionLength(0...1)))) s"
    }
}
