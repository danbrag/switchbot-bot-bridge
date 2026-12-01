import SwiftUI

struct SharedTimingEditor: View {
    let device: DeviceRecord
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var server: String
    @State private var sharedID: String
    @State private var token = ""
    @State private var enrollment = ""
    @State private var setupCode = ""
    @State private var setupServer = ""
    @State private var password = ""
    @State private var exportCode: String?
    @State private var created = false
    @State private var progress: String?
    @State private var issue: String?

    init(device: DeviceRecord, model: AppModel) {
        self.device = device
        self.model = model
        _server = State(initialValue: device.sharedBot?.server.absoluteString ?? "")
        _sharedID = State(initialValue: device.sharedBot?.sharedID.uuidString.lowercased() ?? "")
        _setupServer = State(initialValue: device.sharedBot?.server.absoluteString ?? "")
    }

    private var saving: Bool { progress != nil }
    private var linked: Bool { device.sharedBot != nil || created }

    var body: some View {
        NavigationStack {
            Form {
                if !linked {
                    createSection
                }
                if !created {
                    joinSection
                }
                if linked {
                    shareSection
                }
                if let progress {
                    ProgressView(progress)
                }
                if let issue {
                    Label(issue, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                }
                if device.sharedBot != nil && !created {
                    Section {
                        Button("Turn off shared timing", role: .destructive) {
                            do {
                                try model.disableSharedTiming(device.id)
                                dismiss()
                            } catch {
                                issue = error.localizedDescription
                            }
                        }
                        .frame(minHeight: 44)
                        .disabled(saving)
                    } footer: {
                        Text("This iPhone will use its own timer. Commands from this iPhone will stop updating the other phones’ timer.")
                    }
                }
            }
            .navigationTitle("Shared command timing")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(created ? "Done" : "Cancel") { dismiss() }.disabled(saving)
                }
                if !created {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { save() }
                            .disabled(saving || (enrollment.isEmpty && (server.isEmpty || sharedID.isEmpty || token.isEmpty)))
                    }
                }
            }
        }
        .interactiveDismissDisabled(saving)
    }

    @ViewBuilder private var createSection: some View {
        if let setup = model.serverSetup {
            Section {
                Button("Create shared record", systemImage: "plus.circle") { create() }
                    .frame(minHeight: 44)
                Button("Remove server setup", role: .destructive) { model.removeServerSetup() }
                    .frame(minHeight: 44)
            } header: {
                Text("New shared Bot")
            } footer: {
                Text("Creates a record for \(device.labels.name) on \(setup.server.host() ?? "the server"). Do this on one iPhone only, then share its code with the other iPhone.")
            }
            .disabled(saving)
        } else {
            Section {
                TextField("Server address, like https://example.com", text: $setupServer)
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Server password", text: $password)
                    .textContentType(.password)
                Button("Add server", systemImage: "server.rack") { signIn() }
                    .frame(minHeight: 44)
                    .disabled(setupServer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty)
                DisclosureGroup("Use a setup code instead") {
                    SecureField("Paste server setup code", text: $setupCode)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Save server setup", systemImage: "checkmark.shield") { saveSetup() }
                        .frame(minHeight: 44)
                        .disabled(setupCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } header: {
                Text("New shared Bot")
            } footer: {
                Text("One-time setup for this iPhone. After you add the server, you can create shared records for new Bots here. The password isn’t stored.")
            }
            .disabled(saving)
        }
    }

    private var joinSection: some View {
        Section {
            SecureField("Paste enrollment code", text: $enrollment)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            DisclosureGroup("Enter credentials individually") {
                TextField("HTTPS server address", text: $server)
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Shared Bot ID", text: $sharedID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Access token", text: $token)
                    .textInputAutocapitalization(.never)
            }
        } header: {
            Text(device.sharedBot == nil ? "Join an existing shared Bot" : "Link a different shared record")
        } footer: {
            Text("This code links the Bot you selected, \(device.labels.name), to its shared record. Confirm it’s the same physical Bot on both iPhones.")
        }
        .disabled(saving)
    }

    private var shareSection: some View {
        Section {
            if let exportCode {
                ShareLink(item: exportCode) {
                    Label("Share enrollment code", systemImage: "square.and.arrow.up")
                        .frame(minHeight: 44)
                }
            } else if let settings = device.sharedBot {
                Button("Prepare enrollment code", systemImage: "square.and.arrow.up") {
                    do {
                        exportCode = try model.enrollmentCode(for: settings)
                    } catch {
                        issue = error.localizedDescription
                    }
                }
                .frame(minHeight: 44)
            }
        } header: {
            if created { Text("Shared record created") }
        } footer: {
            Text("Send the code privately to the other iPhone, for example with AirDrop, and paste it under Join an existing shared Bot for the same physical Bot. It contains the Bot’s access token.")
        }
        .disabled(saving)
    }

    private func run(_ label: String, _ work: @escaping @MainActor () async throws -> Void) {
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

    private func signIn() {
        run("Signing in…") {
            try await model.signIn(server: setupServer, password: password)
            password = ""
        }
    }

    private func saveSetup() {
        run("Checking the setup code…") {
            try await model.saveServerSetup(setupCode)
            setupCode = ""
        }
    }

    private func create() {
        run("Creating shared record…") {
            exportCode = try await model.createSharedRecord(for: device.id)
            created = true
        }
    }

    private func save() {
        run("Checking the server…") {
            if !enrollment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let entry = try BotEnrollment.decode(enrollment)
                try await model.enableSharedTiming(device.id, server: entry.server,
                                                   sharedID: entry.id.uuidString, token: entry.token)
            } else {
                try await model.enableSharedTiming(device.id, server: server, sharedID: sharedID, token: token)
            }
            dismiss()
        }
    }
}
