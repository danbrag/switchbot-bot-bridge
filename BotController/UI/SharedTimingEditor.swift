import SwiftUI

struct SharedTimingEditor: View {
    let device: DeviceRecord
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var server: String
    @State private var sharedID: String
    @State private var token = ""
    @State private var saving = false
    @State private var issue: String?

    init(device: DeviceRecord, model: AppModel) {
        self.device = device
        self.model = model
        _server = State(initialValue: device.sharedBot?.server.absoluteString ?? "")
        _sharedID = State(initialValue: device.sharedBot?.sharedID.uuidString.lowercased() ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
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
                } footer: {
                    Text("Enter the same server address, Bot ID, and token on each phone that controls this physical Bot. Each Bot has its own credentials. Command details stay on the phone.")
                }
                .disabled(saving)
                if saving {
                    ProgressView("Checking the server…")
                }
                if let issue {
                    Label(issue, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                }
                if device.sharedBot != nil {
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
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(saving || server.isEmpty || sharedID.isEmpty || token.isEmpty)
                }
            }
        }
        .interactiveDismissDisabled(saving)
    }

    private func save() {
        saving = true
        issue = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                try await model.enableSharedTiming(device.id, server: server, sharedID: sharedID, token: token)
                dismiss()
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}
