import SwiftUI

/// Sharing for one Bot: coordinates commands and the wake timer between iPhones that control the same Bot.
struct BotSharingView: View {
    @Bindable var model: AppModel
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    private enum SharingAction { case start, join }

    private enum Outcome: Equatable {
        case started(code: String)
        case joined
    }

    @State private var outcome: Outcome?
    @State private var enrollment = ""
    @State private var server = ""
    @State private var sharedID = ""
    @State private var token = ""
    @State private var progress: String?
    @State private var activeAction: SharingAction?
    @State private var issue: String?
    @State private var code: String?
    @State private var showConnect = false
    @State private var confirmStop = false

    private var busy: Bool { progress != nil }

    var body: some View {
        let palette = BotPalette(dark: colorScheme == .dark)
        Group {
            if let device = model.devices.first(where: { $0.id == id }) {
                if let outcome {
                    success(outcome, device: device)
                } else if let settings = device.sharedBot {
                    shared(device, settings: settings, palette: palette)
                } else {
                    notShared(device, palette: palette)
                }
            } else {
                ContentUnavailableView("Bot unavailable", systemImage: "questionmark.circle")
            }
        }
        .navigationTitle("Sharing")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(outcome != nil)
        .interactiveDismissDisabled(busy)
        .sheet(isPresented: $showConnect) {
            ConnectSheet(model: model)
        }
    }

    // MARK: Not shared

    private func notShared(_ device: DeviceRecord, palette: BotPalette) -> some View {
        Form {
            Section {
                Text("Share this Bot when more than one iPhone controls it. Commands are coordinated so two phones don’t press at once and the wake timer stays in sync.")
                    .foregroundStyle(palette.secondary)
            }
            Section {
                if model.serverSetup != nil {
                    Button {
                        start(device)
                    } label: {
                        Label("Start sharing this Bot", systemImage: "person.2.badge.plus")
                            .font(.body.weight(.semibold))
                            .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("startSharing")
                } else {
                    Text("Connect this iPhone to your sharing server first.")
                        .foregroundStyle(palette.secondary)
                    Button {
                        showConnect = true
                    } label: {
                        Label("Connect to sharing server", systemImage: "server.rack")
                            .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("connectServer")
                }
                status(.start, palette)
            } header: {
                Text("Start sharing")
            } footer: {
                if let setup = model.serverSetup {
                    Text("For the first iPhone. Creates a shared record for \(device.labels.name) on \(setup.server.host() ?? "the sharing server"). Do this on one iPhone only.")
                } else {
                    Text("For the first iPhone.")
                }
            }
            .disabled(busy)
            Section {
                HStack(spacing: 8) {
                    SecureField("Paste sharing code", text: $enrollment)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("joinCode")
                    PasteButton(payloadType: String.self) { strings in
                        if let text = strings.first { enrollment = text }
                    }
                    .labelStyle(.iconOnly)
                    .buttonBorderShape(.capsule)
                }
                Button {
                    join(device, manual: false)
                } label: {
                    Text("Join")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .disabled(enrollment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("joinButton")
                DisclosureGroup("Enter details manually") {
                    TextField("HTTPS server address", text: $server)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .frame(minHeight: 44)
                    TextField("Shared Bot ID", text: $sharedID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .frame(minHeight: 44)
                    SecureField("Access token", text: $token)
                        .textInputAutocapitalization(.never)
                        .frame(minHeight: 44)
                    Button("Join with these details") { join(device, manual: true) }
                        .frame(minHeight: 44)
                        .disabled(server.isEmpty || sharedID.isEmpty || token.isEmpty)
                }
                status(.join, palette)
            } header: {
                Text("Join from another iPhone")
            } footer: {
                Text("Paste the code from the iPhone that started sharing. It links \(device.labels.name) to the shared record. Confirm it’s the same physical Bot on both iPhones.")
            }
            .disabled(busy)
        }
    }

    @ViewBuilder
    private func status(_ action: SharingAction, _ palette: BotPalette) -> some View {
        if activeAction != action {
            EmptyView()
        } else if let progress {
            HStack(spacing: 10) {
                ProgressView()
                Text(progress)
            }
        } else if let issue {
            Label(issue, systemImage: "exclamationmark.circle")
                .foregroundStyle(palette.warning)
                .accessibilityIdentifier("sharingError")
        }
    }

    // MARK: Success

    private func success(_ outcome: Outcome, device: DeviceRecord) -> some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 72))
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            switch outcome {
            case let .started(code):
                Text("Sharing started")
                    .font(.title2.weight(.semibold))
                    .accessibilityIdentifier("sharingStarted")
                Text("Now send this code to your other iPhone and paste it in the same Bot’s Sharing screen.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                ShareLink(item: code) {
                    Label("Send sharing code", systemImage: "square.and.arrow.up")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("sendSharingCode")
            case .joined:
                Text("Joined")
                    .font(.title2.weight(.semibold))
                    .accessibilityIdentifier("sharingJoined")
                Text("Both iPhones now coordinate commands for \(device.labels.name).")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Spacer()
            Button {
                model.confirm(outcome == .joined ? "Joined sharing for \(device.labels.name)"
                                                 : "Started sharing \(device.labels.name)")
                dismiss()
            } label: {
                Text("Done").font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("sharingDone")
        }
        .padding(24)
        .frame(maxWidth: 480)
        .frame(maxWidth: .infinity)
    }

    // MARK: Shared

    private func shared(_ device: DeviceRecord, settings: SharedBotSettings, palette: BotPalette) -> some View {
        Form {
            Section {
                Label {
                    LabeledContent("Shared", value: settings.server.host() ?? settings.server.absoluteString)
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                .frame(minHeight: 44)
                .accessibilityIdentifier("sharedStatus")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Commands for \(device.labels.name) are coordinated with your other iPhones.")
                    if let presence = bridgePresenceText(device.bridgeSeenAt) {
                        Text(presence).accessibilityIdentifier("bridgePresence")
                    }
                }
            }
            Section {
                if let code {
                    ShareLink(item: code) {
                        Label("Send sharing code to another iPhone", systemImage: "square.and.arrow.up")
                            .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("sendSharingCode")
                } else if let issue {
                    Label(issue, systemImage: "exclamationmark.circle")
                        .foregroundStyle(palette.warning)
                } else {
                    ProgressView()
                }
            } header: {
                Text("Add another iPhone")
            } footer: {
                Text("The code contains an access token. Send it privately, for example with AirDrop.")
            }
            Section {
                Button("Stop sharing on this iPhone", role: .destructive) { confirmStop = true }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("stopSharing")
            } footer: {
                Text("This iPhone will use its own timer. Other iPhones keep sharing until you stop it there too.")
            }
        }
        .task(id: settings) {
            do {
                code = try model.enrollmentCode(for: settings)
                issue = nil
            } catch {
                code = nil
                issue = error.localizedDescription
            }
        }
        .confirmationDialog("Stop sharing \(device.labels.name)?", isPresented: $confirmStop, titleVisibility: .visible) {
            Button("Stop sharing on this iPhone", role: .destructive) { stop(device) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Commands from this iPhone will no longer update the other iPhones’ timer.")
        }
    }

    // MARK: Actions

    private func run(_ action: SharingAction, _ label: String, _ work: @escaping @MainActor () async throws -> Void) {
        activeAction = action
        progress = label
        issue = nil
        Task { @MainActor in
            defer { progress = nil }
            do {
                try await work()
            } catch {
                issue = error.localizedDescription
            }
        }
    }

    private func start(_ device: DeviceRecord) {
        run(.start, "Starting sharing…") {
            outcome = .started(code: try await model.createSharedRecord(for: device.id))
        }
    }

    private func join(_ device: DeviceRecord, manual: Bool) {
        let (entered, address, shared, secret) = (enrollment, server, sharedID, token)
        run(.join, "Checking the server…") {
            if manual {
                try await model.enableSharedTiming(device.id, server: address, sharedID: shared, token: secret)
            } else {
                let entry = try BotEnrollment.decode(entered)
                try await model.enableSharedTiming(device.id, server: entry.server,
                                                   sharedID: entry.id.uuidString, token: entry.token)
            }
            enrollment = ""
            token = ""
            outcome = .joined
        }
    }

    private func stop(_ device: DeviceRecord) {
        do {
            try model.disableSharedTiming(device.id)
            dismiss()
            model.confirm("Stopped sharing \(device.labels.name) on this iPhone")
        } catch {
            issue = error.localizedDescription
        }
    }
}

private struct ConnectSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ServerConnectView(model: model, announce: true)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                }
        }
    }
}
