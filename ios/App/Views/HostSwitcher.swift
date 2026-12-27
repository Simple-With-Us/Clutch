import SwiftUI

/// The server picker, shared by every surface that answers to a host.
///
/// Picking a server is something a person does from wherever they are, so
/// the picker belongs in each surface's toolbar rather than in one of them.
/// The phone's chat, thread and host surfaces and the Mac's chat surface all
/// show this one control, so the Mac has no second copy to drift.
public struct HostSwitcher: View {
    let host: ClutchHost
    let store: HostStore
    /// Whether the label is sized for a header strip rather than a toolbar.
    let compact: Bool
    /// The state to show, when the surface knows better than the probe does.
    let status: HostStatus?
    /// What picking a host does, when the surface does more than switch to it.
    /// A surface with a turn running opens the pick in a new window here,
    /// because switching in place would drop the turn.
    let onSelect: ((ClutchHost) -> Void)?
    let onCheckStatus: (() -> Void)?

    /// The sheet the picker can open.
    private enum Sheet: String, Identifiable {
        case addHost
        case hosts
        var id: String { rawValue }
    }

    @State private var sheet: Sheet?

    public init(
        host: ClutchHost,
        store: HostStore,
        compact: Bool = false,
        status: HostStatus? = nil,
        onCheckStatus: (() -> Void)? = nil,
        onSelect: ((ClutchHost) -> Void)? = nil
    ) {
        self.host = host
        self.store = store
        self.compact = compact
        self.status = status
        self.onSelect = onSelect
        self.onCheckStatus = onCheckStatus
    }

    public var body: some View {
        Menu {
            ForEach(store.hosts) { candidate in
                Button {
                    if let onSelect {
                        onSelect(candidate)
                    } else {
                        store.activate(candidate)
                    }
                } label: {
                    if candidate.id == host.id {
                        Label("\(candidate.name) · \(shownStatus.label)", systemImage: "checkmark")
                    } else {
                        // Every other host carries its reachability, so the
                        // picker shows which ones can actually answer.
                        Label("\(candidate.name) · \(candidate.status.label)", systemImage: candidate.status.symbol)
                    }
                }
                // The picker draws a status mark beside every host, and the
                // mark is a picture:  its colour never reaches the ear.
                // The spoken half names the host and its status in words,
                // the way the owner reads the word beside the mark, and
                // the host the owner is on speaks the state this surface
                // shows rather than the state the probe found.
                .accessibilityLabel(candidate.spokenSummary(status: candidate.id == host.id ? shownStatus : nil))
                .accessibilityAddTraits(candidate.id == host.id ? .isSelected : [])
            }
            Divider()
            Button("Check Host Status", systemImage: "arrow.clockwise") {
                onCheckStatus?()
                Task { await store.refreshStatuses() }
            }
            Button {
                sheet = .addHost
            } label: {
                Label("Add Host", systemImage: "plus")
            }
            Button {
                sheet = .hosts
            } label: {
                Label("Hosts and Settings", systemImage: "gearshape")
            }
        } label: {
            HStack(spacing: 6) {
                // Status is a symbol in a status colour, never colour
                // alone: the shape still reads in grayscale, and the
                // accessibility value below says the word out loud.
                Image(systemName: shownStatus.symbol)
                    .font(compact ? ClutchFont.microStrong : ClutchFont.captionStrong)
                    .foregroundStyle(shownStatus.statusColor)
                    .accessibilityHidden(true)
                Text(host.name)
                    .font(compact ? ClutchFont.captionStrong : .subheadline.weight(.semibold))
                    .foregroundStyle(ClutchColor.textPrimary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(ClutchFont.microStrong)
                    .foregroundStyle(ClutchColor.textPrimary)
            }
        }
        #if os(macOS)
        .menuIndicator(.hidden)
        #endif
        .accessibilityLabel("Host: \(host.name)")
        .accessibilityValue(shownStatus.label)
        // One sheet, not two: SwiftUI honours only the last sheet modifier on
        // a view, so the picker picks which one to present.
        .sheet(item: $sheet) { item in
            if item == .addHost {
                NavigationStack {
                    PairView(showsIntro: false) { payload in
                        store.pair(payload)
                        sheet = nil
                    }
                    .padding(.top, 16)
                    .navigationTitle("Add Host")
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            // A Mac sheet has no way out without this.
                            Button("Cancel") { sheet = nil }
                        }
                    }
                }
            } else {
                HostsSheet(store: store)
            }
        }
    }

    /// The state on show: the surface's word when it has one, else the probe's.
    private var shownStatus: HostStatus { status ?? host.status }
}

/// The colour a host status draws in, from the token layer.
///
/// The picker and the hosts sheet both show where a host stands, so the four
/// states map to one set of colours here rather than two: a host that reads
/// as a success in the picker reads as a success in the sheet, in both
/// appearances.  The colours are the tuned status tokens, so they carry the
/// contrast the token layer already encodes.
extension HostStatus {
    public var statusColor: Color {
        switch self {
        case .online: return ClutchColor.success
        case .notClutch, .needsPairing: return ClutchColor.warning
        case .offline: return ClutchColor.danger
        case .unknown: return ClutchColor.textSecondary
        }
    }
}
