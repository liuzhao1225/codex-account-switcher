import Foundation
import SwitcherCore

enum TestAuthFixture {
    static func jwtToken(claims: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: claims, options: .sortedKeys)
        let payload = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "header.\(payload).signature"
    }

    static func authJSON(
        accountID: String? = nil,
        claimAccountID: String? = nil,
        email: String? = nil,
        planType: String? = nil,
        subscriptionActiveUntil: String? = nil,
        subscriptionLastChecked: String? = nil,
        accessToken: String? = nil,
        idTokenOverride: String? = nil,
        refreshToken: String? = nil,
        lastRefresh: String? = nil,
        userID: String? = nil
    ) throws -> Data {
        var authClaims: [String: Any] = [:]
        if let claimAccountID { authClaims["chatgpt_account_id"] = claimAccountID }
        if let planType { authClaims["chatgpt_plan_type"] = planType }
        if let subscriptionActiveUntil { authClaims["chatgpt_subscription_active_until"] = subscriptionActiveUntil }
        if let subscriptionLastChecked { authClaims["chatgpt_subscription_last_checked"] = subscriptionLastChecked }
        if let userID { authClaims["chatgpt_user_id"] = userID }

        var claims: [String: Any] = [:]
        if let email { claims["email"] = email }
        if !authClaims.isEmpty { claims["https://api.openai.com/auth"] = authClaims }

        var tokens: [String: Any] = [:]
        if let accountID { tokens["account_id"] = accountID }
        if let accessToken { tokens["access_token"] = accessToken }
        if let refreshToken { tokens["refresh_token"] = refreshToken }
        if let idTokenOverride {
            tokens["id_token"] = idTokenOverride
        } else if !claims.isEmpty {
            tokens["id_token"] = try jwtToken(claims: claims)
        }
        var auth: [String: Any] = ["tokens": tokens]
        if let lastRefresh { auth["last_refresh"] = lastRefresh }
        return try JSONSerialization.data(withJSONObject: auth, options: .sortedKeys)
    }
}

struct NoopDesktop: DesktopControlling {
    func closeDesktop() async throws {}
    func reopenDesktop() async throws {}
}
