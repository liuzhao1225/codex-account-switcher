import Foundation

/// Codex reads model_catalog_json at app-server startup. A custom catalog replaces
/// its bundled picker entries; merely proxying /v1/models does not do that.
public enum RoutedModelCatalog {
    public static func data(models: [String]) throws -> Data {
        guard !models.isEmpty, models.allSatisfy(ManualAPIConfiguration.validModelID),
            Set(models).count == models.count
        else { throw ModelListError.invalidResponse }
        let entries: [[String: Any]] = models.enumerated().map { index, id in
            [
                "slug": id,
                "display_name": id,
                "base_instructions":
                    "You are Codex, a coding agent. Follow the user's instructions, use the available tools to complete the task, and verify your changes.",
                "supported_reasoning_levels": [],
                "shell_type": "unified_exec",
                "visibility": "list",
                "supported_in_api": true,
                "priority": index,
                "support_verbosity": false,
                "truncation_policy": ["mode": "tokens", "limit": 10000],
                "experimental_supported_tools": [],
            ]
        }
        return try JSONSerialization.data(withJSONObject: ["models": entries], options: [.sortedKeys])
    }
}
