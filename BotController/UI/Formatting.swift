import Foundation

/// "Voice control (Bot Bridge): Online · seen just now" or "Offline since Today 18:40". Nil if never seen.
func bridgePresenceText(_ seen: Date?, now: Date = .now) -> String? {
    guard let seen else { return nil }
    let age = now.timeIntervalSince(seen)
    if age <= 180 {
        let when = age < 60 ? "just now" : "\(Int(age / 60)) min ago"
        return "Voice control (Bot Bridge): Online · seen \(when)"
    }
    return "Voice control (Bot Bridge): Offline since \(friendlyTime(seen, now: now))"
}

/// "Today 19:02", "Yesterday 19:02", "Dec 1, 19:02", or "Dec 1, 2025, 19:02". Time follows the user's locale.
func friendlyTime(_ date: Date, now: Date = .now) -> String {
    let calendar = Calendar.current
    let time = date.formatted(date: .omitted, time: .shortened)
    if calendar.isDate(date, inSameDayAs: now) { return "Today \(time)" }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
        return "Yesterday \(time)"
    }
    if calendar.isDate(date, equalTo: now, toGranularity: .year) {
        return "\(date.formatted(.dateTime.month(.abbreviated).day())), \(time)"
    }
    return "\(date.formatted(.dateTime.month(.abbreviated).day().year())), \(time)"
}
