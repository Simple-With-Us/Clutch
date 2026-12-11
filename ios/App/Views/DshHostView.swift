import SwiftUI

/// The native surface of the dsh host.
///
/// `dsh web` serves the upstream browser UI, and the apps no longer open it:
/// every surface they show is native.  This tab is the one client that
/// speaks the dsh host's own contract over HTTP and the WebSocket mux, with
/// no WebView and no embedded JavaScript engine.  It is the same client core
/// the iOS and macOS apps share, so a native app on either platform reaches
/// the host the same way.
///
/// The view is deliberately plain: connect, call one endpoint, read the
/// answer.  A native rendering of the host's own UI is the next slice, and it
/// builds on this rather than replacing it.
struct DshHostView: View {
    let host: ClutchHost

    @State private var client = DshHostClient()
    @State private var endpoint: String = "session/list"
    @State private var resultText: String = ""
    @State private var errorMessage: String?
    @State private var isCalling = false
    @State private var isConnecting = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Host") {
                    LabeledContent("Name", value: host.name)
                    LabeledContent("Address", value: host.address)
                    LabeledContent("State", value: stateLabel)
                    Button {
                        Task { await connect() }
                    } label: {
                        Text(client.state == .connected ? "Reconnect" : "Connect")
                    }
                    .disabled(isConnecting || isCalling)
                }

                Section("Call") {
                    TextField("Endpoint", text: $endpoint)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                        .font(.body.monospaced())
                    Button {
                        Task { await call() }
                    } label: {
                        if isCalling {
                            ProgressView()
                        } else {
                            Text("Send")
                        }
                    }
                    .disabled(isCalling || isConnecting || endpoint.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                if let errorMessage {
                    Section("Error") {
                        ClutchErrorBanner(
                            state: ClutchErrorBannerState(severity: .error, message: errorMessage)
                        )
                            .textSelection(.enabled)
                    }
                }

                if !resultText.isEmpty {
                    Section("Result") {
                        Text(resultText)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }

                Section("Events") {
                    LabeledContent("Received", value: String(client.events.count))
                }
            }
            .navigationTitle("Host")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    HostSwitcher(host: host, store: HostStore.shared, compact: true)
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .task(id: host.pairingKey) {
                await connect()
            }
        }
    }

    // MARK: - Actions

    private func connect() async {
        // One connection at a time: two overlapping attempts would race on
        // the client's own state and leave stale text on screen.
        guard !isConnecting, !isCalling else { return }
        errorMessage = nil
        resultText = ""
        isConnecting = true
        defer { isConnecting = false }
        await client.connect(to: host)
        if case .failed(let reason) = client.state {
            errorMessage = reason
        }
    }

    private func call() async {
        let target = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !isCalling, !isConnecting else { return }
        isCalling = true
        errorMessage = nil
        defer { isCalling = false }
        do {
            let value = try await client.call(method: target)
            resultText = Self.describe(value)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Presentation

    private var stateLabel: String {
        switch client.state {
        case .disconnected: return "Disconnected"
        case .connecting: return "Connecting"
        case .connected: return "Connected"
        case .failed: return "Failed"
        }
    }

    /// Render a host value as readable text.
    ///
    /// The host's answers are JSON, and a native client shows them as JSON:
    /// reformatting them into prose would hide exactly the structure a caller
    /// is reading.
    private static func describe(_ value: DshJSONValue) -> String {
        guard let data = try? JSONEncoder().encode(value) else { return String(describing: value) }
        guard let text = String(data: data, encoding: .utf8) else { return String(describing: value) }
        return text
    }
}
