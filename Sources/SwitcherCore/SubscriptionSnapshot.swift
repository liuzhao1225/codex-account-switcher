import Foundation

/// The subscription window in a saved Codex login. This is a dated login snapshot,
/// not a live billing query or a promise that the plan will renew.
public struct SubscriptionSnapshot: Equatable, Sendable {
    public let activeUntil: Date
    public let lastChecked: Date

    public init(activeUntil: Date, lastChecked: Date) {
        self.activeUntil = activeUntil
        self.lastChecked = lastChecked
    }
}
