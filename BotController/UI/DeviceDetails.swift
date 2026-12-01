import SwiftUI

struct DeviceDetails: View {
    @Bindable var model: AppModel
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var showLabels = false
    @State private var showRelink = false
    @State private var showSharedTiming = false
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
