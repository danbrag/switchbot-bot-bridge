import SwiftUI

struct DeviceDetails: View {
    @Bindable var model: AppModel
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var showLabels = false
    @State private var showRelink = false
    @State private var showSharedTiming = false
    @State private var showManualState = false
    @State private var refreshingManualState = false
    @State private var confirmRemoval = false
    @State private var confirmPress = false

    var body: some View {
        if let device = model.devices.first(where: { $0.id == id }) {
            List {
                Section("Bot info") {
                    if let snapshot = device.lastInfo {
                        let info = snapshot.info
                        LabeledContent("Battery", value: "\(info.battery)%")
                        LabeledContent("Firmware", value: info.firmware)
                            .accessibilityIdentifier("firmwareSnapshot")
                        LabeledContent("Motor strength", value: "\(info.motorStrength)%")
                        LabeledContent("Raw mode", value: info.rawMode.hexByte)
                        LabeledContent("Updated", value: snapshot.date.formatted(date: .abbreviated, time: .shortened))
                    } else {
                        Text("No info snapshot saved.").foregroundStyle(.secondary)
                    }
                    Button("Refresh info", systemImage: "arrow.clockwise") { model.send(.info, device: id) }
                        .frame(minHeight: 44)
                        .disabled(!model.canSend(device))
                    if let work = model.work, work.device == id {
                        ProgressView(work.label)
                        Button("Cancel", action: model.cancelOperation)
                            .frame(minHeight: 44)
                    }
                    if model.radio != .ready {
                        RadioPanel(state: model.radio)
                    }
                    if device.requiresAuthentication {
                        Label("Password-protected Bots are unsupported.", systemImage: "lock")
                    }
                }
                ThermostatWakeSection(
                    tap: Binding(
                        get: { device.wakeTap },
                        set: { model.configureWake(id, tap: $0, delay: device.wakeDelay) }
                    ),
                    delay: Binding(
                        get: { device.wakeDelay },
                        set: { model.configureWake(id, tap: device.wakeTap, delay: $0) }
                    )
                )
                .disabled(model.work != nil || model.storageIssue != nil)
                Section {
                    Button("Send PRESS", systemImage: "hand.tap") { confirmPress = true }
                        .frame(minHeight: 44)
                        .disabled(!model.canSend(device))
                } footer: {
                    Text("PRESS sends a separate Bot command. Its motion depends on the Bot’s mode.")
                }
                if !model.simulated {
                    Section {
                        Button {
                            showSharedTiming = true
                        } label: {
                            LabeledContent("Shared command timing", value: device.sharedBot == nil ? "Off" : "On")
                                .frame(minHeight: 44)
                        }
                        .disabled(model.work != nil || model.storageIssue != nil)
                    }
                }
                Section {
                    if let manual = device.latestManualState {
                        LabeledContent("Manually reported", value: manual.direction.title)
                        LabeledContent("Reported at", value: manual.date.formatted(date: .abbreviated, time: .shortened))
                    }
                    if let acknowledged = device.lastAcknowledged {
                        LabeledContent("Last Bot acknowledgment", value: acknowledged.direction.title)
                    }
                    Button("Record manual state", systemImage: "pencil") { showManualState = true }
                        .frame(minHeight: 44)
                        .disabled(model.work != nil || model.storageIssue != nil)
                    if device.sharedBot != nil {
                        Button("Refresh shared manual state", systemImage: "arrow.clockwise") {
                            refreshingManualState = true
                            Task {
                                defer { refreshingManualState = false }
                                do { try await model.refreshManualState(for: id) }
                                catch { model.errorMessage = error.localizedDescription }
                            }
                        }
                        .frame(minHeight: 44)
                        .disabled(refreshingManualState)
                    }
                }
                history(device)
                Section {
                    Button("Edit name and labels", systemImage: "pencil") { showLabels = true }
                        .frame(minHeight: 44)
                    Button("Reconnect Bot", systemImage: "antenna.radiowaves.left.and.right") { showRelink = true }
                        .frame(minHeight: 44)
                        .disabled(model.work != nil || model.storageIssue != nil)
                    Button("Remove Bot", systemImage: "trash", role: .destructive) { confirmRemoval = true }
                        .frame(minHeight: 44)
                        .disabled(model.work != nil || model.storageIssue != nil)
                } footer: {
                    Text("The saved ON/OFF acknowledgment records the Bot’s reply. Physical state and motor completion are unknown.")
                }
            }
            .navigationTitle(device.labels.name)
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showLabels) {
                LabelsEditor(title: "Edit Bot", initial: device.labels) { labels, _ in
                    if model.rename(id, labels: labels) { showLabels = false }
                }
            }
            .sheet(isPresented: $showRelink) {
                DiscoveryView(model: model, replacing: id)
            }
            .sheet(isPresented: $showSharedTiming) {
                SharedTimingEditor(device: device, model: model)
            }
            .sheet(isPresented: $showManualState) {
                ManualStateEditor(device: device, model: model)
            }
            .task(id: device.sharedBot) {
                try? await model.refreshManualState(for: id)
            }
            .alert("Send PRESS?", isPresented: $confirmPress) {
                Button("Send PRESS") { model.send(.press, device: id) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("PRESS may move \(device.labels.name). Its motion depends on the Bot’s mode.")
            }
            .confirmationDialog("Remove \(device.labels.name)?", isPresented: $confirmRemoval, titleVisibility: .visible) {
                Button("Remove Bot", role: .destructive) {
                    if model.remove(id) { dismiss() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This deletes the Bot’s local history and saved selection in Shortcuts.")
            }
        } else {
            ContentUnavailableView("Bot unavailable", systemImage: "questionmark.circle")
        }
    }

    private func history(_ device: DeviceRecord) -> some View {
        Section {
            if device.history.isEmpty {
                Text("No commands recorded.").foregroundStyle(.secondary)
            }
            ForEach(device.history) { attempt in
                DisclosureGroup {
                    if attempt.purpose == .wake { LabeledContent("Bluetooth command", value: attempt.action.title) }
                    if let message = attempt.message { Text(message) }
                    if let packet = attempt.rawReply {
                        LabeledContent("Raw notification", value: packet.isEmpty ? "Empty packet" : packet.hexBytes)
                    }
                    if let status = attempt.status {
                        LabeledContent("Status byte", value: status.hexByte)
                    }
                    if let timing = attempt.timing {
                        if let connection = timing.connectionMS {
                            LabeledContent("BLE connection", value: "\(connection.formatted(.number.precision(.fractionLength(0)))) ms")
                        }
                        if let acknowledgment = timing.acknowledgmentMS {
                            LabeledContent("Write to Bot reply", value: "\(acknowledgment.formatted(.number.precision(.fractionLength(0)))) ms")
                        }
                        if timing.ignoredNotifications > 0 {
                            LabeledContent("Ignored notifications", value: String(timing.ignoredNotifications))
                        }
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(attempt.title) · \(attempt.outcome.title)")
                            .font(.body.weight(.medium))
                        Text("\(attempt.startedAt.formatted(date: .abbreviated, time: .shortened)) · \(attempt.source.title)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 44, alignment: .leading)
                }
            }
        } header: {
            Text("Command history")
        } footer: {
            if !device.history.isEmpty { Text("Most recent 40 attempts. Connection and reply times are measured separately.") }
        }
    }
}


private struct ManualStateEditor: View {
    let device: DeviceRecord
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var saving = false
    @State private var issue: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button("Record ON") { save(.on) }.frame(minHeight: 44)
                    Button("Record OFF") { save(.off) }.frame(minHeight: 44)
                } footer: {
                    Text("Record what you observed on the appliance. This resets the wake timer without sending Bluetooth.")
                }
                .disabled(saving)
                if saving { ProgressView("Saving state…") }
                if let issue { Label(issue, systemImage: "exclamationmark.circle") }
            }
            .navigationTitle("Record manual state")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
            }
        }
        .interactiveDismissDisabled(saving)
    }

    private func save(_ direction: BotDirection) {
        saving = true
        issue = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                try await model.recordManualState(direction, device: device.id)
                dismiss()
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}
