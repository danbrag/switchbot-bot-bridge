import SwiftUI

struct DeviceDetails: View {
    @Bindable var model: AppModel
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var showLabels = false
    @State private var showRelink = false
    @State private var showManualState = false
    @State private var refreshingManualState = false
    @State private var confirmRemoval = false
    @State private var confirmPress = false

    var body: some View {
        if let device = model.devices.first(where: { $0.id == id }) {
            List {
                stateSection(device)
                Section {
                    NavigationLink {
                        BotSharingView(model: model, id: id)
                    } label: {
                        LabeledContent("Shared with other iPhones", value: device.sharedBot == nil ? "Off" : "On")
                            .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("sharingRow")
                } header: {
                    Text("Sharing")
                } footer: {
                    if device.sharedBot != nil, let presence = bridgePresenceText(device.bridgeSeenAt) {
                        Text(presence)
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
                botSection(device)
                Section("History") {
                    NavigationLink {
                        CommandHistoryView(model: model, id: id)
                    } label: {
                        LabeledContent("Command history", value: "\(device.history.count)")
                            .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("commandHistory")
                }
                Section {
                    Button("Send PRESS", systemImage: "hand.tap") { confirmPress = true }
                        .frame(minHeight: 44)
                        .disabled(!model.canSend(device))
                    Button("Reconnect Bot", systemImage: "antenna.radiowaves.left.and.right") { showRelink = true }
                        .frame(minHeight: 44)
                        .disabled(model.work != nil || model.storageIssue != nil)
                    if let info = device.lastInfo?.info {
                        LabeledContent("Raw mode", value: info.rawMode.hexByte)
                    }
                } header: {
                    Text("Advanced")
                } footer: {
                    Text("PRESS sends a separate Bot command. Its motion depends on the Bot’s mode.")
                }
                Section {
                    Button("Edit name and labels", systemImage: "pencil") { showLabels = true }
                        .frame(minHeight: 44)
                    Button("Remove Bot", systemImage: "trash", role: .destructive) { confirmRemoval = true }
                        .frame(minHeight: 44)
                        .disabled(model.work != nil || model.storageIssue != nil)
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
            .sheet(isPresented: $showManualState) {
                ManualStateSheet(model: model, id: id)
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

    private func stateSection(_ device: DeviceRecord) -> some View {
        let state = LastKnownState(device)
        return Section {
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent("Last known state", value: state.value)
                    .font(.body.weight(.semibold))
                Text(state.source)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .frame(minHeight: 44, alignment: .leading)
            .accessibilityElement(children: .combine)
            Button("Set state manually", systemImage: "pencil") { showManualState = true }
                .frame(minHeight: 44)
                .disabled(model.work != nil || model.storageIssue != nil)
                .accessibilityIdentifier("setStateManually")
            if device.lastKnown?.kind != .thisPhone, let confirmed = device.lastAcknowledged {
                LabeledContent("Last Bot confirmation",
                               value: "\(confirmed.direction.title) · \(friendlyTime(confirmed.date))")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if device.sharedBot != nil {
                Button("Refresh from other iPhones", systemImage: "arrow.clockwise") {
                    refreshingManualState = true
                    Task {
                        defer { refreshingManualState = false }
                        do {
                            try await model.refreshManualState(for: id)
                            model.confirm("Refreshed from other iPhones")
                        } catch {
                            model.errorMessage = error.localizedDescription
                        }
                    }
                }
                .frame(minHeight: 44)
                .disabled(refreshingManualState)
            }
        } header: {
            Text("State")
        } footer: {
            Text("Last known state comes from Bot confirmations (from this iPhone or another device) and manual entries. It can differ from the thermostat if someone changes it by hand.")
        }
    }

    private func botSection(_ device: DeviceRecord) -> some View {
        Section("Bot") {
            if let snapshot = device.lastInfo {
                let info = snapshot.info
                LabeledContent("Battery", value: "\(info.battery)%")
                LabeledContent("Firmware", value: info.firmware)
                    .accessibilityIdentifier("firmwareSnapshot")
                LabeledContent("Motor strength", value: "\(info.motorStrength)%")
                LabeledContent("Updated", value: friendlyTime(snapshot.date))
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
    }
}

struct CommandHistoryView: View {
    let model: AppModel
    let id: UUID

    var body: some View {
        if let device = model.devices.first(where: { $0.id == id }) {
            List {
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
                } footer: {
                    if !device.history.isEmpty { Text("Most recent 40 attempts. Connection and reply times are measured separately.") }
                }
            }
            .navigationTitle("Command history")
            .navigationBarTitleDisplayMode(.inline)
        } else {
            ContentUnavailableView("Bot unavailable", systemImage: "questionmark.circle")
        }
    }
}

/// Records what someone did to the thermostat by hand. Nothing is sent over Bluetooth.
struct ManualStateSheet: View {
    @Bindable var model: AppModel
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var saving = false
    @State private var issue: String?

    var body: some View {
        let palette = BotPalette(dark: colorScheme == .dark)
        let device = model.devices.first { $0.id == id }
        let current = device.map(LastKnownState.init)?.direction
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Use this when someone changes the thermostat by hand. Nothing is sent to the Bot.")
                        .foregroundStyle(palette.secondary)
                    let layout = typeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
                    layout {
                        stateButton(.on, current: current, color: palette.on, ink: palette.onInk, device: device)
                        stateButton(.off, current: current, color: palette.off, ink: palette.offInk, device: device)
                    }
                    .disabled(saving || device == nil)
                    if device?.sharedBot != nil {
                        Text("Also updates your other iPhones.")
                            .font(.footnote)
                            .foregroundStyle(palette.secondary)
                    }
                    if saving {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Saving…")
                        }
                    }
                    if let issue {
                        Label(issue, systemImage: "exclamationmark.circle")
                            .foregroundStyle(palette.warning)
                            .accessibilityIdentifier("setStateError")
                    }
                }
                .frame(maxWidth: 560, alignment: .leading)
                .padding(18)
                .frame(maxWidth: .infinity)
            }
            .background(palette.background.ignoresSafeArea())
            .navigationTitle("Set state manually")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
            }
        }
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(320), .large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(saving)
    }

    private func stateButton(_ direction: BotDirection, current: BotDirection?, color: Color, ink: Color,
                             device: DeviceRecord?) -> some View {
        let selected = current == direction
        return Button {
            save(direction, name: device?.labels.name ?? "Bot")
        } label: {
            Label("It’s \(direction.title)", systemImage: direction == .on ? "poweron" : "poweroff")
                .font(.title3.weight(.semibold))
                .padding(.horizontal, 13)
                .padding(.vertical, 11)
                .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
                .overlay {
                    RoundedRectangle(cornerRadius: 15).strokeBorder(ink, lineWidth: selected ? 3 : 0)
                }
        }
        .buttonStyle(BotButtonStyle(color: color, ink: ink))
        .accessibilityValue(selected ? "Current" : "")
        .accessibilityIdentifier(direction == .on ? "setStateOn" : "setStateOff")
    }

    private func save(_ direction: BotDirection, name: String) {
        saving = true
        issue = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                try await model.recordManualState(direction, device: id)
                dismiss()
                model.confirm("\(name) set to \(direction.title)")
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}
