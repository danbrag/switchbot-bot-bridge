import Foundation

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
