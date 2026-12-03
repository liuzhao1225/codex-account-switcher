import Foundation

struct OfficialAccountRecovery: Codable {
    let profileID: UUID
    let credential: Data
    let config: Data?
}
