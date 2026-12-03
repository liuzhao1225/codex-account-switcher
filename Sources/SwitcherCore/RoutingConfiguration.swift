import Foundation

/// Private on-disk recovery data. Never included in account/UI snapshots.
public struct RoutingConfigurationState: Codable, Sendable {
    public var suspended = false
    public let providerID: UUID
    public var targetID: UUID
    public var modelIDs: [String]?
    public var defaultModel: String?
    public var upstreamFormat: UpstreamAPIFormat?
    public let port: UInt16
    public let token: String
    public var originalCredential: Data?
    public var originalConfig: Data?
    public let installedCredential: Data
    public var installedConfig: Data
}

public struct RoutingUpstreamCredential: Sendable {
    public let baseURL: URL
    public let key: String
    public let format: UpstreamAPIFormat
    public let model: String?
}
