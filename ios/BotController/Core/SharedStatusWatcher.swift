import Foundation

/// Keeps one shared Bot's server state fresh while the app is in the foreground. It only reads state and
/// never sends a Bot command. Uses the server's long-poll watch, backs off on errors, and falls back to
/// polling `status` when the server is too old to offer the watch.
@MainActor
struct SharedStatusWatcher {
    typealias Sleep = @Sendable (Duration) async throws -> Void

    nonisolated static let maxBackoff = 30
    static let pollInterval: Duration = .seconds(30)

    let settings: SharedBotSettings
    let api: any SharedBotStateManaging
    var sleep: Sleep = { try await Task.sleep(for: $0) }
    var pollInterval: Duration = SharedStatusWatcher.pollInterval
    /// Called on the main actor with every reply.
    let apply: @MainActor (SharedBotStatus) -> Void

    /// Runs until cancelled.
    func run() async {
        var cursor: String?
        var failures = 0
        var polling = false
        let clock = ContinuousClock()
        while !Task.isCancelled {
            do {
                if polling {
                    apply(try await api.status(settings))
                    failures = 0
                    try await sleep(pollInterval)
                    continue
                }
                let started = clock.now
                if let reply = try await api.watch(settings, cursor: cursor) {
                    let unchanged = reply.cursor == cursor
                    cursor = reply.cursor
                    apply(reply.status)
                    failures = 0
                    // A server that answers an unchanged cursor immediately must not make this a busy loop.
                    if unchanged && clock.now - started < .seconds(1) { try await sleep(.seconds(1)) }
                } else {
                    polling = true
                }
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                let delay = Self.backoff(failures: failures)
                failures += 1
                do { try await sleep(.seconds(delay)) } catch { return }
            }
        }
    }

    /// 1, 2, 4, 8, 16, then 30 seconds.
    nonisolated static func backoff(failures: Int) -> Int {
        min(maxBackoff, 1 << min(failures, 5))
    }
}
