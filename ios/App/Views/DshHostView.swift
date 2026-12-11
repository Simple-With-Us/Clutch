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
/// The screen is a status screen:  the first thing the owner reads is how
/// the host stands — whether it answers, when the app last heard from it,
/// what the sidecar on that host can run, and what to do when it cannot be
/// reached.  Every value on it comes from something the app really knows;
/// a value the app has no source for is left out rather than invented.
///
/// The raw JSON-RPC console is still here, because it is how the contract
/// itself is read.  It sits behind a Diagnostics disclosure, so the status
/// is what the owner sees first and the console is one tap away.
struct DshHostView: View {
    let host: ClutchHost

    @State private var client = DshHostClient()
    @State private var endpoint: String = "session/list"
    @State private var resultText: String = ""
    @State private var errorMessage: String?
    @State private var isCalling = false
    @State private var isConnecting = false
    @State private var sidecar: DshHostStatus.Sidecar = .unknown
    @State private var engines: [String]?
    @State private var isDiagnosticsOpen = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Status") {
                    ForEach(status.rows) { row in
                        LabeledContent(row.label, value: row.value)
                    }
                    Button {
                        Task { await connect() }
                    } label: {
                        Text(client.state == .connected ? "Reconnect" : "Connect")
                    }
                    .disabled(status.isBusy)
                }

                if let guidance = status.guidance {
                    Section("What To Do") {
                        Text(guidance)
                            .font(ClutchFont.body)
                            .textSelection(.enabled)
                    }
                }

                if let errorMessage {
                    Section("Error") {
                        ClutchErrorBanner(
                            state: ClutchErrorBannerState(severity: .error, message: errorMessage)
                        )
                            .textSelection(.enabled)
                    }
                }

                Section("Diagnostics") {
                    DisclosureGroup(isExpanded: $isDiagnosticsOpen) {
                        console
                    } label: {
                        Label("Diagnostics", systemImage: "stethoscope")
                    }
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

    /// What the status section shows.
    ///
    /// The model assembles the rows from what the app knows, so the view
    /// draws them and holds none of the wording itself.
    private var status: DshHostStatus {
        DshHostStatus(
            name: host.name,
            address: host.address,
            state: client.state,
            sidecar: sidecar,
            engines: engines,
            lastContact: client.lastContactAt,
            lastConfirmedOnline: host.lastConfirmedOnlineAt,
            isBusy: isConnecting || isCalling
        )
    }

    /// The raw console, folded behind the disclosure.
    ///
    /// The endpoint, the Send button and the answer are the same controls
    /// they were before the disclosure:  the same call, the same result,
    /// the same button that is disabled while a call is in flight.
    @ViewBuilder
    private var console: some View {
        VStack(alignment: .leading, spacing: ClutchSpacing.base) {
            TextField("Endpoint", text: $endpoint)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                #endif
                .font(.body.monospaced())
                .disabled(status.isBusy)
            Button {
                Task { await call() }
            } label: {
                if isCalling {
                    ProgressView()
                } else {
                    Text("Send")
                }
            }
            .disabled(status.isBusy || endpoint.trimmingCharacters(in: .whitespaces).isEmpty)
            if !resultText.isEmpty {
                Text(resultText)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
            LabeledContent("Received", value: String(client.events.count))
            if let clientId = client.clientId {
                LabeledContent("Client", value: clientId)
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
        await refreshStatus()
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

    /// Ask the host's sidecar how it stands and what it can run.
    ///
    /// The sidecar is the app's own source for both:  its health route says
    /// whether it answers this device, and its engine catalog says which
    /// engines it offers.  A host that does not answer leaves the rows
    /// saying so; nothing here guesses on the host's behalf.
    private func refreshStatus() async {
        sidecar = await readSidecarHealth()
        engines = await readEngines()
    }

    /// The sidecar's own answer about itself.
    private func readSidecarHealth() async -> DshHostStatus.Sidecar {
        do {
            let health = try await SessionsClient(host: host).health()
            return health.ok ? .healthy : .unreachable("The sidecar reported a problem.")
        } catch ChatClientError.missingToken {
            return .notPaired
        } catch {
            return .unreachable(error.localizedDescription)
        }
    }

    /// The engines the host's catalog offers.
    private func readEngines() async -> [String]? {
        do {
            let catalog = try await EngineCatalogClient(host: host).fetch()
            return catalog.availableEngines.map(\.label)
        } catch {
            return nil
        }
    }

    // MARK: - Presentation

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
