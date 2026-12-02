import Foundation

/// The process-wide store shared by the app, its intents, and the widget extension.
enum SharedStore {
    static let live: Result<DeviceStore, any Error> = Result { try DeviceStore.live() }
}
