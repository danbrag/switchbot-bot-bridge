import SwiftUI

struct BotPalette {
    let dark: Bool
    var background: Color { dark ? Color(rgb: 0x111418) : Color(rgb: 0xEEF1F5) }
    var card: Color { dark ? Color(rgb: 0x1D232B) : .white }
    var accent: Color { Color(rgb: dark ? 0xA5BFFF : 0x284D93) }
    var on: Color { Color(rgb: dark ? 0xC5E7D2 : 0xD5EFDF) }
    var off: Color { Color(rgb: dark ? 0x333D49 : 0xE4EAF2) }
    var onInk: Color { Color(rgb: 0x163D2A) }
    var offInk: Color { Color(rgb: dark ? 0xF0F3F8 : 0x26364A) }
    var quiet: Color { Color(rgb: dark ? 0x262E39 : 0xF2F5F9) }
    var secondary: Color { Color(rgb: dark ? 0xAFBAC9 : 0x515B68) }
    var warning: Color { Color(rgb: dark ? 0xFFD190 : 0x774600) }
}

private extension Color {
    init(rgb: UInt32) {
        self.init(red: Double((rgb >> 16) & 0xFF) / 255,
                  green: Double((rgb >> 8) & 0xFF) / 255, blue: Double(rgb & 0xFF) / 255)
    }
}

struct DevicesView: View {
    @Bindable var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var showDiscovery = false
    @State private var showSettings = false
    @State private var manualTarget: SheetID?

    private struct SheetID: Identifiable { let id: UUID }

    var body: some View {
        let palette = BotPalette(dark: colorScheme == .dark)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if model.simulated {
                        Label("Simulation · No Bluetooth writes", systemImage: "testtube.2")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.accent)
                    }
                    if let issue = model.storageIssue {
                        StatusPanel(title: "History unavailable", message: issue, icon: "externaldrive.badge.exclamationmark")
                    }
                    if model.radio != .ready && model.radio != .inactive {
                        RadioPanel(state: model.radio)
                    }
                    if model.devices.isEmpty && model.storageIssue == nil {
                        emptyState(palette)
                    }
                    ForEach(model.devices) { device in
                        DeviceCard(device: device, work: model.work?.device == device.id ? model.work : nil,
                                   enabled: model.canSend(device), palette: palette,
                                   send: { model.send($0, device: device.id) }, cancel: model.cancelOperation,
                                   dismissWarning: { model.dismissWarning(device.id, attemptID: $0) },
                                   setState: { manualTarget = SheetID(id: device.id) })
                    }
                }
                .frame(maxWidth: 680)
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 30)
                .frame(maxWidth: .infinity)
            }
            .refreshable { await model.refreshAllShared() }
            .background(palette.background.ignoresSafeArea())
            .navigationTitle("Devices")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showSettings = true
                    } label: {
                        Label("Settings", systemImage: "gearshape")
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityIdentifier("settingsButton")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showDiscovery = true
                    } label: {
                        Label("Add Bot", systemImage: "plus")
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .disabled(model.work != nil || model.storageIssue != nil)
                }
            }
            .navigationDestination(for: UUID.self) { id in
                DeviceDetails(model: model, id: id)
            }
            .sheet(isPresented: $showDiscovery) {
                DiscoveryView(model: model, replacing: nil)
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(model: model)
            }
            .sheet(item: $manualTarget) { target in
                ManualStateSheet(model: model, id: target.id)
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = model.toast {
                ToastView(message: toast, palette: palette)
                    .padding(.bottom, 24)
                    .padding(.horizontal, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: model.toast)
        .sensoryFeedback(.success, trigger: model.toast) { _, new in new != nil }
        .onChange(of: model.toast) { _, new in
            if let new { AccessibilityNotification.Announcement(new).post() }
        }
        .tint(palette.accent)
        .commandError($model.errorMessage)
    }

    private func emptyState(_ palette: BotPalette) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.title2.weight(.medium))
                .frame(width: 50, height: 50)
                .foregroundStyle(palette.accent)
                .background(palette.quiet, in: RoundedRectangle(cornerRadius: 15))
                .accessibilityHidden(true)
            Text("Add your first Bot")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text("Keep your iPhone near a SwitchBot Bot to find it. Connecting for setup won’t move the Bot.")
                .foregroundStyle(palette.secondary)
            Button {
                showDiscovery = true
            } label: {
                Label("Find nearby Bots", systemImage: "magnifyingglass")
                    .frame(minHeight: 44)
                    .padding(.horizontal, 8)
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(23)
        .background(palette.card, in: RoundedRectangle(cornerRadius: 24))
    }
}

/// What this iPhone believes about the thermostat, and where that belief comes from.
struct LastKnownState {
    let direction: BotDirection?
    let source: String

    var value: String { direction?.title ?? "Unknown" }

    init(_ device: DeviceRecord) {
        func time(_ date: Date) -> String { friendlyTime(date) }
        if let known = device.lastKnown {
            direction = known.direction
            switch known.kind {
            case .manual:
                source = "Set manually · \(time(known.date))"
            case .otherDevice:
                source = "Confirmed by another device · \(time(known.date))"
            case .thisPhone:
                source = "Bot confirmed · \(time(known.date))"
                    + (device.lastAcknowledged.map { [.shortcut, .widget].contains($0.source) ? " · \($0.source.title)" : "" } ?? "")
            }
        } else {
            direction = nil
            source = "Send ON or OFF, or set it manually."
        }
    }
}

private struct DeviceCard: View {
    let device: DeviceRecord
    let work: AppModel.Work?
    let enabled: Bool
    let palette: BotPalette
    let send: (BotAction) -> Void
    let cancel: () -> Void
    let dismissWarning: (UUID) -> Void
    let setState: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "button.programmable")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(palette.accent)
                    .frame(width: 44, height: 44)
                    .background(palette.quiet, in: RoundedRectangle(cornerRadius: 13))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(device.labels.name)
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    if !device.labels.room.isEmpty {
                        Text(device.labels.room)
                            .font(.subheadline)
                            .foregroundStyle(palette.secondary)
                    }
                    if device.sharedBot != nil {
                        Label("Shared", systemImage: "person.2.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accent)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(palette.quiet, in: Capsule())
                            .padding(.top, 3)
                            .accessibilityLabel("Shared with other iPhones")
                            .accessibilityIdentifier("sharedBadge")
                    }
                }
                Spacer(minLength: 0)
            }
            statePanel
            if let uncertainty = device.physicalUncertainty,
               device.dismissedWarningIDs?.contains(uncertainty.id) != true {
                StatusPanel(title: uncertainty.physicalNotice,
                            message: uncertainty.message,
                            icon: "exclamationmark.triangle", tint: palette.warning,
                            dismiss: { dismissWarning(uncertainty.id) })
            }
            if let attempt = device.latestAttempt, attempt.id != device.physicalUncertainty?.id,
               device.dismissedWarningIDs?.contains(attempt.id) != true {
                attemptStatus(attempt)
            }
            if let notice = device.sharedTimingNotice {
                StatusPanel(title: "Sharing", message: notice, icon: "antenna.radiowaves.left.and.right",
                            tint: palette.warning)
            }
            if device.requiresAuthentication {
                StatusPanel(title: "Authentication required", message: "Password-protected Bots are unsupported.",
                            icon: "lock", tint: palette.warning)
            }
            if typeSize.isAccessibilitySize {
                VStack(spacing: 10) { actionButtons }
            } else {
                HStack(spacing: 10) { actionButtons }
            }
            if let work {
                HStack {
                    ProgressView(work.label)
                    Spacer()
                    Button("Cancel", action: cancel)
                        .frame(minHeight: 44)
                }
            }
            footer
        }
        .padding(19)
        .background(palette.card, in: RoundedRectangle(cornerRadius: 24))
    }

    private var statePanel: some View {
        let state = LastKnownState(device)
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
        return layout {
            VStack(alignment: .leading, spacing: 5) {
                Text("Last known state")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(palette.secondary)
                Text(state.value)
                    .font(.system(.largeTitle, design: .rounded).weight(.semibold))
                Text(state.source)
                    .font(.footnote)
                    .foregroundStyle(palette.secondary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("lastAcknowledgedCommand")
            Button(action: setState) {
                Label("Set state", systemImage: "pencil")
                    .frame(minHeight: 44)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(work != nil)
            .accessibilityLabel("Set state manually")
            .accessibilityHint("Records the thermostat's state without sending anything to \(device.labels.name)")
            .accessibilityIdentifier("setStateButton")
        }
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.quiet, in: RoundedRectangle(cornerRadius: 15))
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if let snapshot = device.lastInfo {
                let stale = Date().timeIntervalSince(snapshot.date) >= 24 * 60 * 60
                Label("Battery \(snapshot.info.battery)%" + (stale ? " (stale)" : ""), systemImage: "battery.75percent")
                    .font(.footnote)
                    .foregroundStyle(stale ? palette.warning : palette.secondary)
            }
            Spacer(minLength: 0)
            NavigationLink(value: device.id) {
                HStack(spacing: 4) {
                    Text("Details")
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Details for \(device.labels.name)")
            .accessibilityIdentifier("botDetails")
        }
    }

    private func attemptStatus(_ attempt: CommandAttempt) -> some View {
        Group {
            if attempt.isPending && work == nil {
                StatusPanel(title: "\(attempt.title) in progress", message: nil, icon: "clock")
            } else if [.notSent, .rejected, .unknown].contains(attempt.outcome) {
                StatusPanel(title: "\(attempt.title) · \(attempt.outcome.title)",
                            message: attempt.message, icon: "exclamationmark.circle", tint: palette.warning,
                            dismiss: { dismissWarning(attempt.id) })
            }
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        actionButton(.on, note: device.labels.onLabel, color: palette.on, ink: palette.onInk)
        actionButton(.off, note: device.labels.offLabel, color: palette.off, ink: palette.offInk)
    }

    private func actionButton(_ action: BotAction, note: String, color: Color, ink: Color) -> some View {
        Button {
            send(action)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Label(action == .on ? "Turn on" : "Turn off", systemImage: action == .on ? "poweron" : "poweroff")
                    .font(.body.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if !note.isEmpty {
                    Text(note)
                        .font(.footnote)
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, minHeight: 59, alignment: .leading)
        }
        .buttonStyle(BotButtonStyle(color: color, ink: ink))
        .disabled(!enabled)
        .accessibilityIdentifier(action == .on ? "turnBotOn" : "turnBotOff")
        .accessibilityHint("Sends the \(action.title) command to \(device.labels.name)")
    }
}

struct BotButtonStyle: ButtonStyle {
    let color: Color
    let ink: Color
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(ink)
            .background(color, in: RoundedRectangle(cornerRadius: 15))
            .opacity(enabled ? (configuration.isPressed ? 0.72 : 1) : 0.55)
    }
}

private struct ToastView: View {
    let message: String
    let palette: BotPalette

    var body: some View {
        Label {
            Text(message)
        } icon: {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(palette.offInk)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(palette.card, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.secondary.opacity(0.25)))
            .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("toast")
    }
}

struct StatusPanel: View {
    let title: String
    let message: String?
    let icon: String
    var tint: Color?
    var dismiss: (() -> Void)?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = BotPalette(dark: colorScheme == .dark)
        let titleColor = tint ?? palette.secondary
        HStack(alignment: .top, spacing: 4) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon)
                    .foregroundStyle(titleColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(titleColor)
                    if let message {
                        Text(message).font(.subheadline).foregroundStyle(palette.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if let dismiss {
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(titleColor)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss warning")
                .accessibilityHint(title)
                .accessibilityIdentifier("dismissWarning")
                .padding(.vertical, -8)
                .padding(.trailing, -8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(titleColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct RadioPanel: View {
    let state: RadioState
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            StatusPanel(title: state.message, message: nil, icon: "antenna.radiowaves.left.and.right")
            if state == .denied {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                .frame(minHeight: 44)
            }
        }
    }
}

extension View {
    func commandError(_ message: Binding<String?>) -> some View {
        alert("Bot Controller", isPresented: Binding(get: { message.wrappedValue != nil },
                                                      set: { if !$0 { message.wrappedValue = nil } })) {
            Button("OK", role: .cancel) { message.wrappedValue = nil }
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }
}

#if DEBUG
#Preview("Simulated · Dark") { DevicesView(model: AppServices.simulatedModel(populated: true)).preferredColorScheme(.dark) }
#Preview("Simulated · Empty") { DevicesView(model: AppServices.simulatedModel(populated: false)) }
#endif
