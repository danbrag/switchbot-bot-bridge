import AppIntents
import SwiftUI
import WidgetKit

struct SelectBotIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Choose Bot"
    static let description: IntentDescription? = "Choose which saved Bot this widget controls."

    @Parameter(title: "Bot") var bot: SavedBotEntity?
}

struct BotEntry: TimelineEntry {
    enum Content {
        case unconfigured
        case removed
        case unavailable
        case bot(BotWidgetSnapshot)
    }

    let date: Date
    let content: Content
}

struct BotProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> BotEntry {
        BotEntry(date: .now, content: .bot(.sample))
    }

    func snapshot(for configuration: SelectBotIntent, in context: Context) async -> BotEntry {
        if context.isPreview { return BotEntry(date: .now, content: .bot(.sample)) }
        return entry(for: configuration)
    }

    func timeline(for configuration: SelectBotIntent, in context: Context) async -> Timeline<BotEntry> {
        let now = Date.now
        let shared = await refreshSharedState(for: configuration)
        // Shared Bots can change from other phones or the Mac bridge, so look again sooner.
        let next = now.addingTimeInterval(shared ? 15 * 60 : 3600)
        return Timeline(entries: [entry(for: configuration, at: now)], policy: .after(next))
    }

    /// Reads the server's state for a shared Bot into the store. Any failure leaves the stored data as is.
    /// Returns whether the chosen Bot is shared.
    private func refreshSharedState(for configuration: SelectBotIntent) async -> Bool {
        guard let chosen = configuration.bot, let store = try? SharedStore.live.get(),
              let device = (try? store.devices())?.first(where: { $0.id == chosen.id }),
              let settings = device.sharedBot else { return false }
        if let status = try? await SharedBotAPI().status(settings) {
            try? store.recordSharedStatus(device.id, status: status, shared: settings)
        }
        return true
    }

    private func entry(for configuration: SelectBotIntent, at date: Date = .now) -> BotEntry {
        guard let chosen = configuration.bot else { return BotEntry(date: date, content: .unconfigured) }
        do {
            let devices = try SharedStore.live.get().devices()
            guard let device = devices.first(where: { $0.id == chosen.id }) else {
                return BotEntry(date: date, content: .removed)
            }
            return BotEntry(date: date, content: .bot(BotWidgetSnapshot(device)))
        } catch {
            return BotEntry(date: date, content: .unavailable)
        }
    }
}

struct BotWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: BotEntry

    var body: some View {
        switch entry.content {
        case .unconfigured: message("Edit widget to choose a Bot", symbol: "slider.horizontal.3")
        case .removed: message("This Bot is no longer saved. Edit widget to choose another.", symbol: "questionmark.circle")
        case .unavailable: message("Bot data is unavailable. Unlock your iPhone and try again.", symbol: "lock")
        case let .bot(snapshot): content(snapshot)
        }
    }

    private func message(_ text: String, symbol: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.title2)
            Text(text).font(.footnote).multilineTextAlignment(.center)
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func content(_ bot: BotWidgetSnapshot) -> some View {
        let isMedium = family == .systemMedium
        return VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(bot.name).font(.headline).lineLimit(1)
                if isMedium, !bot.room.isEmpty {
                    Text(bot.room).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            statusBlock(bot)
            Spacer(minLength: 0)
            if let pending = bot.pendingTitle {
                Label("\(pending) in progress", systemImage: "hourglass").font(.caption2).foregroundStyle(.orange)
            }
            if let problem = bot.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").font(.caption2)
                    .foregroundStyle(.orange).lineLimit(2)
            }
            buttons(bot)
        }
    }

    private func statusBlock(_ bot: BotWidgetSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(stateTitle(bot.state)).font(.title2.bold()).foregroundStyle(stateColor(bot.state))
            if let date = bot.stateDate {
                Group {
                    Text(date, style: .relative) + Text(" ago")
                    if let source = bot.source { Text(source.title) }
                }
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            } else {
                Text("No command recorded").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .invalidatableContent()
        .accessibilityElement(children: .combine)
    }

    private func buttons(_ bot: BotWidgetSnapshot) -> some View {
        let entity = SavedBotEntity(id: bot.id, name: bot.name, room: bot.room)
        return HStack(spacing: 8) {
            Button(intent: BotCommandIntent(bot: entity, direction: .on)) {
                Text("On").frame(maxWidth: .infinity)
            }
            .accessibilityLabel("Turn \(bot.name) on")
            Button(intent: BotCommandIntent(bot: entity, direction: .off)) {
                Text("Off").frame(maxWidth: .infinity)
            }
            .accessibilityLabel("Turn \(bot.name) off")
        }
        .buttonStyle(.bordered)
        .font(.footnote.weight(.semibold))
    }

    private func stateTitle(_ state: BotWidgetSnapshot.State) -> String {
        switch state {
        case .on: "ON"
        case .off: "OFF"
        case .unknown: "Unknown"
        }
    }

    private func stateColor(_ state: BotWidgetSnapshot.State) -> Color {
        switch state {
        case .on: .green
        case .off: .primary
        case .unknown: .secondary
        }
    }
}

struct BotControlWidget: Widget {
    let kind = "BotControl"

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: kind, intent: SelectBotIntent.self, provider: BotProvider()) { entry in
            BotWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Bot")
        .description("Shows a saved Bot's last known state and sends On or Off.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@main
struct BotControllerWidgetBundle: WidgetBundle {
    var body: some Widget {
        BotControlWidget()
    }
}
