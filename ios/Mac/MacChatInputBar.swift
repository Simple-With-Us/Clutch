import SwiftUI
import UniformTypeIdentifiers

/// Native input bar for the Mac chat surface
struct MacChatInputBar: View {
    @Binding var draft: String
    var sending: Bool
    var onSend: () -> Void
    var onStop: () -> Void
    var onQueue: () -> Void
    var onSteer: () -> Void
    var canSteer: Bool = false
    var isSteering: Bool = false
    var dictationState: DictationAffordanceState = .idle
    var onMic: () -> Void = {}
    var attachments: [ChatAttachment] = []
    var onAttach: () -> Void = {}
    var onRemoveAttachment: (ChatAttachment) -> Void = { _ in }
    var onPaste: () -> Void = {}
    var onProviders: ([NSItemProvider]) -> Void = { _ in }
    @State private var isDropTargeted = false
    /// The attachment open in Quick Look, if one is open.
    @State private var previewedAttachment: PreviewedAttachment?

    @AppStorage(MacBusySendMode.storageKey)
    private var busySendModeRawValue = MacBusySendMode.defaultMode.rawValue

    private var busySendMode: MacBusySendMode {
        let preferred = MacBusySendMode(rawValue: busySendModeRawValue) ?? .queue
        return preferred == .steer && !canSteer ? .queue : preferred
    }

    /// Whether the microphone is open right now.
    private var isDictating: Bool { dictationState.isRecording }

    var body: some View {
        VStack(spacing: 4) {
            // The dictation strip, the same one the phone composers show,
            // so a refused permission reads the same on the Mac.
            if dictationState.isVisible {
                DictationAffordanceBanner(state: dictationState, horizontalInset: 0)
            }
            if !attachments.isEmpty {
                VStack(alignment: .leading, spacing: ClutchSpacing.tight) {
                    ForEach(attachments) { attachment in
                        attachmentRow(attachment)
                    }
                }
                .padding(.horizontal, 12)
            }

            HStack(alignment: .bottom, spacing: 8) {
                Button(action: onMic) {
                    Image(systemName: isDictating ? "mic.fill" : "mic")
                        .font(ClutchFont.callout)
                        .foregroundStyle(isDictating ? Color.red : Color.secondary)
                }
                .buttonStyle(.plain)
                .clutchFocusRing()
                .accessibilityLabel(isDictating ? "Stop Dictation" : "Dictate")
                .help(isDictating ? "Stop Dictation" : "Dictate A Message")

                Button(action: onAttach) {
                    Image(systemName: "paperclip")
                        .font(ClutchFont.callout)
                        .foregroundStyle(Color.secondary)
                }
                .buttonStyle(.plain)
                .clutchFocusRing()
                .accessibilityLabel("Attach File")
                .help("Attach A File")

                Button(action: onPaste) {
                    Image(systemName: "doc.on.clipboard")
                        .font(ClutchFont.callout)
                        .foregroundStyle(Color.secondary)
                }
                .buttonStyle(.plain)
                .clutchFocusRing()
                .accessibilityLabel("Paste Image Or File")
                .help("Paste An Image Or A File")

                TextField("Message The Agent…", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...8)
                    .accessibilityIdentifier("message-draft")
                    .help(sending ? "Write your next message while the agent works" : "Message The Agent")
                    .onSubmit(sendUsingDefaultAction)

                if sending {
                    Button(action: sendUsingDefaultAction) {
                        Label(busySendMode.title, systemImage: busySendMode.symbol)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (busySendMode == .steer && isSteering))
                    .accessibilityLabel("\(busySendMode.title) Message")
                    .help(busySendMode.explanation)
                    .keyboardShortcut(.return, modifiers: .command)

                    Menu {
                        Button {
                            onQueue()
                        } label: {
                            Label("Queue Message", systemImage: MacBusySendMode.queue.symbol)
                        }
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        Button {
                            onSteer()
                        } label: {
                            Label("Steer Current Turn", systemImage: MacBusySendMode.steer.symbol)
                        }
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !canSteer || isSteering)
                        .help(steerHelp)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            // The size stays fixed on purpose:  the glyph is a
                            // graphic, not text, and a glyph that scaled with
                            // Dynamic Type would break the button row.
                            .font(.system(size: 20))
                    }
                    .menuStyle(.borderlessButton)
                    .accessibilityLabel("Choose How To Send")
                    .help("Queue this message or steer the current turn")

                    Button(action: onStop) {
                        Image(systemName: "stop.circle.fill")
                            // The size stays fixed on purpose:  the glyph is a
                            // graphic, not text, and a glyph that scaled with
                            // Dynamic Type would break the button row.
                            .font(.system(size: 24))
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                    .clutchFocusRing()
                    .accessibilityLabel("Stop")
                    .help("Stop This Turn")
                } else {
                    Button(action: onSend) {
                        Image(systemName: "arrow.up.circle.fill")
                            // The size stays fixed on purpose:  the glyph is a
                            // graphic, not text, and a glyph that scaled with
                            // Dynamic Type would break the button row.
                            .font(.system(size: 24))
                    }
                    .buttonStyle(.plain)
                    .clutchFocusRing()
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel("Send Message")
                    .help("Send (Return)")
                    .keyboardShortcut(.return, modifiers: .command)
                }
            }

            HStack(spacing: 8) {
                Text(footerText)
                    .font(ClutchFont.micro)
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
                if draft.count >= 200 {
                    Text("\(draft.count)")
                        .font(ClutchFont.monoMicro)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.clutchBackground)
        // Paste and drop take the same providers; no keyboard shortcut on
        // the paste button, which would steal the field's text pastes.
        .onPasteCommand(of: [.image, .fileURL], perform: onProviders)
        .onDrop(of: [.image, .fileURL], isTargeted: $isDropTargeted) { providers in
            onProviders(providers)
            return !providers.isEmpty
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: ClutchRadius.composer)
                    .stroke(Color.accentColor, lineWidth: 2)
                    .padding(.horizontal, 8)
            }
        }
        .sheet(item: $previewedAttachment) { item in
            AttachmentQuickLookView(url: item.url, title: item.title)
                .frame(minWidth: 520, minHeight: 360)
                .onDisappear {
                    // The bytes were written to a temporary file for Quick
                    // Look, so the file goes when the sheet closes.
                    AttachmentQuickLook.remove(item)
                }
        }
    }

    /// One attachment waiting on the next turn: the mark, the name, the
    /// real size, a way to open it and a way to remove it.
    private func attachmentRow(_ attachment: ChatAttachment) -> some View {
        HStack(spacing: ClutchSpacing.base) {
            AttachmentThumbnail(attachment: attachment)
            VStack(alignment: .leading, spacing: ClutchSpacing.hair) {
                Text(attachment.displayName)
                    .font(ClutchFont.caption)
                    .lineLimit(1)
                HStack(spacing: ClutchSpacing.tight) {
                    Text(AttachmentPreview.sizeLabel(for: attachment))
                        .font(ClutchFont.monoMicro)
                        .foregroundStyle(.secondary)
                    if let note = AttachmentPreview.presentation(for: attachment).note {
                        Text(note)
                            .font(ClutchFont.micro)
                            .foregroundStyle(ClutchColor.warning)
                    }
                }
            }
            Spacer(minLength: 0)
            Button {
                openPreview(attachment)
            } label: {
                Image(systemName: "eye")
                    .font(ClutchFont.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .clutchFocusRing()
            .accessibilityLabel("Open \(attachment.displayName)")
            .help("Open \(attachment.displayName)")
            Button {
                onRemoveAttachment(attachment)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(ClutchFont.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .clutchFocusRing()
            .accessibilityLabel("Remove \(attachment.displayName)")
        }
        .padding(.horizontal, ClutchSpacing.base)
        .padding(.vertical, ClutchSpacing.tight)
        .background(Color.clutchSecondaryBackground, in: RoundedRectangle(cornerRadius: ClutchRadius.control))
    }

    /// Open an attachment in Quick Look.  The bytes travel as base64, so
    /// they are written to a temporary file first.
    private func openPreview(_ attachment: ChatAttachment) {
        guard let item = AttachmentQuickLook.temporaryFile(for: attachment) else { return }
        previewedAttachment = item
    }

    /// Tooltip for the Steer item. When steering is off it says why, so a
    /// greyed-out item is never a mystery.
    private var steerHelp: String {
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Type a message to steer the current turn." }
        if isSteering { return "A steer is already being sent." }
        if canSteer { return "Give the active turn a new instruction without stopping it." }
        return "Steering is unavailable for this session: the Muse backend did not advertise steering (a native-only launch or an older host). Queue the message instead."
    }

    private var footerText: String {
        if sending {
            return Copy.gap(
                "Working…",
                "Queue sends after this turn; Steer gives the active turn a new instruction."
            )
        }
        return Copy.macComposerKeys
    }

    private func sendUsingDefaultAction() {
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if sending {
            switch busySendMode {
            case .queue: onQueue()
            case .steer: onSteer()
            }
        } else {
            onSend()
        }
    }
}
