import SwiftUI

struct SettingsView: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var confirmDisconnect = false
    @State private var showConnect = false

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    var body: some View {
        let palette = BotPalette(dark: colorScheme == .dark)
        NavigationStack {
            Form {
                Section {
                    if let setup = model.serverSetup {
                        Label {
                            LabeledContent("Connected", value: setup.server.host() ?? setup.server.absoluteString)
                        } icon: {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        }
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("serverConnected")
                        LabeledContent("Shared Bots",
                                       value: "\(model.devices.filter { $0.sharedBot != nil }.count) of \(model.devices.count)")
                            .frame(minHeight: 44)
                        Button("Disconnect this iPhone", role: .destructive) { confirmDisconnect = true }
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("disconnectServer")
                    } else {
                        Button {
                            showConnect = true
                        } label: {
                            HStack {
                                Label("Connect to sharing server", systemImage: "server.rack")
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier("connectServer")
                    }
                } header: {
                    Text("Sharing server")
                } footer: {
                    if model.serverSetup == nil {
                        Text("Connect once on each iPhone to share Bots between them.")
                    }
                }
                Section("About") {
                    LabeledContent("Version", value: version)
                    if model.simulated {
                        Label("Simulation · No Bluetooth writes", systemImage: "testtube.2")
                            .foregroundStyle(palette.accent)
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: $showConnect) {
                ServerConnectView(model: model)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.frame(minHeight: 44)
                }
            }
            .confirmationDialog("Disconnect this iPhone?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
                Button("Disconnect this iPhone", role: .destructive) { model.removeServerSetup() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Bots that are already shared keep working. You only need to connect again to create new shared Bots.")
            }
        }
        .tint(palette.accent)
    }
}

/// Connects this iPhone to the sharing server. Used from Settings and from a Bot's Sharing screen.
struct ServerConnectView: View {
    @Bindable var model: AppModel
    var announce = false
    var onConnected: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var server = ""
    @State private var password = ""
    @State private var setupCode = ""
    @State private var working = false
    @State private var issue: String?
    @State private var connectedHost: String?
    @FocusState private var focus: Field?

    private enum Field { case address, password, code }

    private var addressEmpty: Bool { server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        let palette = BotPalette(dark: colorScheme == .dark)
        Group {
            if let connectedHost {
                success(connectedHost)
            } else {
                form(palette)
            }
        }
        .navigationTitle("Sharing server")
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(working)
    }

    private func form(_ palette: BotPalette) -> some View {
        Form {
            Section {
                TextField("https://example.com", text: $server)
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .address)
                    .submitLabel(.next)
                    .onSubmit { focus = .password }
                    .frame(minHeight: 44)
                    .accessibilityLabel("Server address")
                    .accessibilityIdentifier("serverAddress")
                SecureField("Server password", text: $password)
                    .textContentType(.password)
                    .focused($focus, equals: .password)
                    .submitLabel(.go)
                    .onSubmit { if canConnect { connect() } }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("serverPassword")
            } header: {
                Text("Server")
            } footer: {
                Text("Enter the address and password of your sharing server. The password isn’t stored.")
            }
            .disabled(working)
            Section {
                Button(action: connect) {
                    Text("Connect")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .disabled(!canConnect || working)
                .accessibilityIdentifier("connectButton")
                status(palette)
            }
            Section {
                DisclosureGroup("Use a setup code instead") {
                    SecureField("Paste setup code", text: $setupCode)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focus, equals: .code)
                        .submitLabel(.go)
                        .onSubmit { if canConnectWithCode { connectWithCode() } }
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("setupCode")
                    Button("Connect", action: connectWithCode)
                        .frame(minHeight: 44)
                        .disabled(!canConnectWithCode || working)
                        .accessibilityIdentifier("connectWithCode")
                }
            }
            .disabled(working)
        }
        // Dragging the form must not steal the first tap on Connect while the keyboard is open.
        .scrollDismissesKeyboard(.never)
        .onChange(of: server) { _, _ in issue = nil }
        .onChange(of: password) { _, _ in issue = nil }
        .onChange(of: setupCode) { _, _ in issue = nil }
    }

    private var canConnect: Bool { !addressEmpty && !password.isEmpty }
    private var canConnectWithCode: Bool { !setupCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func connect() {
        focus = nil
        let address = server, secret = password
        run { try await model.signIn(server: address, password: secret) }
    }

    private func connectWithCode() {
        focus = nil
        let code = setupCode
        run { try await model.saveServerSetup(code) }
    }

    @ViewBuilder
    private func status(_ palette: BotPalette) -> some View {
        if working {
            HStack(spacing: 10) {
                ProgressView()
                Text("Connecting…")
            }
        } else if let issue {
            Label(issue, systemImage: "exclamationmark.circle")
                .foregroundStyle(palette.warning)
                .accessibilityIdentifier("connectError")
        }
    }

    private func success(_ host: String) -> some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 72))
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            Text("Connected to \(host)")
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("connectedMessage")
            Text("You can now start sharing Bots from each Bot’s details.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
            Button {
                if announce { model.confirm("Connected to \(host)") }
                dismiss()
            } label: {
                Text("Done").font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("connectDone")
        }
        .padding(24)
        .frame(maxWidth: 480)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationBarBackButtonHidden()
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        working = true
        issue = nil
        Task { @MainActor in
            defer { working = false }
            do {
                try await work()
                setupCode = ""
                password = ""
                connectedHost = model.serverSetup.map { $0.server.host() ?? $0.server.absoluteString }
                onConnected?()
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}

#if DEBUG
#Preview("Settings · Simulated") { SettingsView(model: AppServices.simulatedModel(populated: true)) }
#endif
