import SwiftUI

struct DiscoveryView: View {
    @Bindable var model: AppModel
    let replacing: UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var selection: NearbyBot?

    var body: some View {
        NavigationStack {
            List {
                if model.simulated {
                    Label("Simulated devices", systemImage: "testtube.2")
                }
                if replacing != nil {
                    Text("Choose the same physical Bot. Reconnecting keeps its saved name and command history.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Bring the iPhone close to the Bot. Setup verifies its Bluetooth connection without moving the arm.")
                        .foregroundStyle(.secondary)
                }
                if let work = model.work {
                    ProgressView(work.label)
                    Button("Cancel verification", action: model.cancelOperation)
                        .frame(minHeight: 44)
                } else if model.scanning {
                    HStack {
                        ProgressView("Looking for Bots…")
                        Spacer()
                        Button("Stop", action: model.stopScan)
                            .frame(minHeight: 44)
                    }
                } else {
                    if model.radio != .ready && model.radio != .inactive {
                        RadioPanel(state: model.radio)
                    }
                    Button(model.didScan ? "Scan again" : "Scan for Bots", systemImage: "dot.radiowaves.left.and.right") {
                        model.scan()
                    }
                    .frame(minHeight: 44)
                }
                if !model.nearby.isEmpty {
                    Section("Nearby Bots") {
                        ForEach(model.nearby) { bot in
                            let existing = model.devices.first { $0.peripheralID == bot.id }
                            Button {
                                selection = bot
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(existing?.labels.name ?? bot.displayName)
                                        .font(.headline)
                                    Text(bot.rssi == 127 ? "Signal unavailable" : "Signal \(bot.rssi) dBm")
                                        .foregroundStyle(.secondary)
                                    if bot.advertisement.requiresAuthentication {
                                        Label("Authentication required", systemImage: "lock")
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .frame(minHeight: 44, alignment: .leading)
                            }
                            .disabled(model.work != nil || (existing != nil && existing?.id != replacing))
                            .accessibilityHint(existing != nil && existing?.id != replacing ? "Already saved" : "Select this Bot")
                        }
                    }
                } else if model.didScan && !model.scanning && model.radio == .ready {
                    Label("No Bots found. Move closer and scan again.", systemImage: "magnifyingglass")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(replacing == nil ? "Add Bot" : "Reconnect Bot")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .frame(minHeight: 44)
                        .disabled(model.work != nil)
                }
            }
            .sheet(item: $selection) { bot in
                if let replacing {
                    NavigationStack {
                        Form {
                            Section {
                                Text(bot.displayName)
                                Text("Make sure this is the same physical Bot before linking it to the saved history.")
                            }
                            AdvertisementDiagnostics(advertisement: bot.advertisement)
                            if let work = model.work {
                                ProgressView(work.label)
                                Button("Cancel verification", action: model.cancelOperation)
                                    .frame(minHeight: 44)
                            } else {
                                Button("Verify and reconnect") {
                                    model.save(bot, labels: nil, replacing: replacing) { dismiss() }
                                }
                                .frame(minHeight: 44)
                            }
                        }
                        .navigationTitle("Confirm Bot")
                    }
                    .interactiveDismissDisabled(model.work != nil)
                    .commandError($model.errorMessage)
                } else {
                    LabelsEditor(title: "Name this Bot", initial: DeviceLabels(name: bot.displayName),
                                 busy: model.work != nil, cancelWork: model.cancelOperation,
                                 advertisement: bot.advertisement, offersWakeSetup: true) { labels, wakeTap in
                        model.save(bot, labels: labels, replacing: nil, wakeTap: wakeTap) { dismiss() }
                    }
                    .interactiveDismissDisabled(model.work != nil)
                    .commandError($model.errorMessage)
                }
            }
            .onDisappear { model.stopScan() }
        }
        .interactiveDismissDisabled(model.work != nil)
    }
}

struct LabelsEditor: View {
    let title: String
    @State var labels: DeviceLabels
    let busy: Bool
    var cancelWork: (() -> Void)?
    var advertisement: BotAdvertisement?
    let offersWakeSetup: Bool
    @State private var wakeTap: WakeTap?
    let save: (DeviceLabels, WakeTap?) -> Void
    @Environment(\.dismiss) private var dismiss

    init(title: String, initial: DeviceLabels, busy: Bool = false, cancelWork: (() -> Void)? = nil,
         advertisement: BotAdvertisement? = nil, offersWakeSetup: Bool = false,
         save: @escaping (DeviceLabels, WakeTap?) -> Void) {
        self.title = title
        self._labels = State(initialValue: initial)
        self.busy = busy
        self.cancelWork = cancelWork
        self.advertisement = advertisement
        self.offersWakeSetup = offersWakeSetup
        self.save = save
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $labels.name)
                    TextField("Room (optional)", text: $labels.room)
                }
                .disabled(busy)
                Section {
                    TextField("ON label (optional)", text: $labels.onLabel)
                    TextField("OFF label (optional)", text: $labels.offLabel)
                } header: {
                    Text("Custom action labels")
                } footer: {
                    Text("Describe the Bot’s existing actions, such as “Double press” or “Single press.” These labels only appear in this app.")
                }
                .disabled(busy)
                if offersWakeSetup {
                    ThermostatWakeSection(tap: $wakeTap).disabled(busy)
                }
                if let advertisement { AdvertisementDiagnostics(advertisement: advertisement) }
                if busy {
                    ProgressView("Verifying Bluetooth…")
                    if let cancelWork {
                        Button("Cancel verification", action: cancelWork)
                            .frame(minHeight: 44)
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .frame(minHeight: 44)
                        .disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save(labels.trimmed, wakeTap) }
                        .frame(minHeight: 44)
                        .disabled(labels.trimmed.name.isEmpty || busy)
                }
            }
        }
    }
}


private struct AdvertisementDiagnostics: View {
    let advertisement: BotAdvertisement

    var body: some View {
        DisclosureGroup("Bluetooth advertisement") {
            LabeledContent("Service data", value: advertisement.serviceDataUUID)
            LabeledContent("Model", value: "H (0x48)")
            LabeledContent("Company", value: advertisement.company.title)
        }
        .frame(minHeight: 44)
    }
}


struct ThermostatWakeSection: View {
    @Binding var tap: WakeTap?
    var delay: Binding<Int>?
    @State private var choosingTap = false

    var body: some View {
        Section {
            Toggle("Wake thermostat after idle", isOn: Binding(
                get: { tap != nil || choosingTap },
                set: { enabled in
                    choosingTap = enabled
                    if !enabled { tap = nil }
                }
            ))
            .frame(minHeight: 44)
            .accessibilityIdentifier("wakeAfterIdle")
            if choosingTap {
                Text("Choose a verified single-tap command")
                    .font(.subheadline)
                Button("Use PRESS") { select(.press) }
                    .frame(minHeight: 44)
                Button("Use OFF") { select(.off) }
                    .frame(minHeight: 44)
            } else if let tap {
                Button {
                    choosingTap = true
                } label: {
                    LabeledContent("Wake command", value: tap.action.title)
                        .frame(minHeight: 44)
                }
                if let delay {
                    Stepper(value: delay, in: DeviceRecord.wakeDelayRange) {
                        LabeledContent("Wait after wake", value: "\(delay.wrappedValue) sec")
                    }
                    .frame(minHeight: 44)
                }
            }
        } footer: {
            Text("After more than 45 seconds without a recorded Bot action, ON and OFF send the wake command before continuing. Timing includes other phones when shared timing is enabled. Choose a command you’ve tested on this Bot. An extra tap can act on a thermostat that is already awake.")
        }
    }

    private func select(_ selected: WakeTap) {
        tap = selected
        choosingTap = false
    }
}
