using System.Text;
using System.Text.Json;

// Executed only by the shared Swift tests with a temporary CODEX_HOME.
internal static class RpcFixture
{
    private static readonly string[] OverrideEnvVars =
    [
        "CODEX_API_KEY",
        "CODEX_ACCESS_TOKEN",
        "OPENAI_API_KEY",
        "OPENAI_BASE_URL",
        "OPENAI_FEDERATION_RULE_ID",
        "OPENAI_IDENTITY_TOKEN_FILE",
        "CODEX_SQLITE_HOME",
        "CODEX_REFRESH_TOKEN_URL_OVERRIDE",
        "CODEX_REVOKE_TOKEN_URL_OVERRIDE",
    ];

    public static async Task<int> RunAsync(string[] args)
    {
        var home = Environment.GetEnvironmentVariable("CODEX_HOME") ?? throw new Exception("Missing fixture home");
        var foundOverrides = OverrideEnvVars.Where(name => Environment.GetEnvironmentVariable(name) != null).ToArray();
        if (foundOverrides.Length > 0)
        {
            await File.AppendAllLinesAsync(Path.Combine(home, "env-overrides"), foundOverrides);
        }
        var launchesPath = Path.Combine(home, "launches");
        if (File.Exists(launchesPath)) {
            foreach (var previous in await File.ReadAllLinesAsync(launchesPath)) {
                if (!int.TryParse(previous, out var pid) || pid == Environment.ProcessId) continue;
                try {
                    using var other = System.Diagnostics.Process.GetProcessById(pid);
                    if (!other.HasExited) await File.WriteAllTextAsync(Path.Combine(home, "overlap"), "yes");
                } catch (ArgumentException) { }
            }
        }
        await File.AppendAllTextAsync(launchesPath, Environment.ProcessId + "\n");
        var scenario = (await File.ReadAllTextAsync(Path.Combine(home, "fixture-mode"))).Trim();
        var catalogArg = args.FirstOrDefault(arg => arg.Contains("model_catalog_json=", StringComparison.Ordinal));
        if (scenario == "reject-model-catalog" && catalogArg is not null) {
            await Console.Error.WriteLineAsync($"Error: failed to parse {catalogArg} as JSON: missing field `future_required_field`");
            return 1;
        }
        if (scenario == "fail-startup") {
            await Console.Error.WriteLineAsync("Error: unrelated startup failure while logging model_catalog_json options");
            return 1;
        }
        using var input = new StreamReader(Console.OpenStandardInput(), Encoding.UTF8);
        while (await input.ReadLineAsync() is { } line) {
            using var document = JsonDocument.Parse(line); var message = document.RootElement;
            if (!message.TryGetProperty("id", out var id)) continue;
            var method = message.GetProperty("method").GetString();
            await File.AppendAllTextAsync(Path.Combine(home, "requests"), method + "\n");
            if ((scenario == "hold-initialize" && method == "initialize") ||
                (scenario == "hold-quota" && method == "account/rateLimits/read") ||
                (scenario == "hold-identity" && method == "account/read")) {
                while (!File.Exists(Path.Combine(home, "release"))) await Task.Delay(10);
            }
            if (scenario == "timeout" || (scenario == "quota-timeout" && method == "account/rateLimits/read")) continue;
            if (scenario == "exit-once" && method == "account/rateLimits/read" && !File.Exists(Path.Combine(home, "exited"))) {
                await File.WriteAllTextAsync(Path.Combine(home, "exited"), "yes");
                return 0;
            }
            if (method == "account/rateLimitResetCredit/consume") {
                if (scenario == "consume-error") {
                    await Console.Out.WriteLineAsync(JsonSerializer.Serialize(new {
                        id = id.GetInt32(),
                        error = new { code = 409, message = "credit already consumed" }
                    }));
                    await Console.Out.FlushAsync();
                    continue;
                }
                if (scenario.StartsWith("consume-", StringComparison.Ordinal)) {
                    var validParams = message.TryGetProperty("params", out var p)
                        && p.TryGetProperty("creditId", out var cid) && cid.GetString() == "c-verify"
                        && p.TryGetProperty("idempotencyKey", out var ik) && ik.GetString() == "k-verify";
                    if (!validParams) {
                        await Console.Out.WriteLineAsync(JsonSerializer.Serialize(new {
                            id = id.GetInt32(),
                            error = new { code = 400, message = "missing consume params" }
                        }));
                        await Console.Out.FlushAsync();
                        continue;
                    }
                }
            }
            if (method == "account/read" && scenario == "malformed-json") {
                await Console.Out.WriteLineAsync("not-valid-json");
                await Console.Out.FlushAsync();
                continue;
            }
            object result = method switch {
                "account/read" => scenario switch {
                    "identity-email-only" => (object)new { account = new { email = "fallback@example.test" } },
                    "identity-workspace-routing" => new {
                        account = new { type = "chatgpt", email = "pro@example.test", planType = "pro", workspaceName = (string?)null },
                        userId = "user-not-workspace",
                        requiresOpenaiAuth = true,
                        workspaceRouting = new {
                            chatgptAccountId = "ws-routed",
                            backendOrigin = "https://chatgpt.com",
                            accountRoutingOverride = "NO_CONSTRAINT"
                        }
                    },
                    "identity-routing-conflict" => new {
                        account = new { accountId = "ws-legacy", email = "pro@example.test" },
                        workspaceRouting = new { chatgptAccountId = "ws-different" }
                    },
                    _ => new { account = new { accountId = "fixture", email = "fixture@example.test" } }
                },
                "account/rateLimits/read" => scenario switch {
                    "usage-codex-bucket" => (object)new {
                        rateLimitResetCredits = new {
                            credits = new object[] {
                                new { id = "c1", status = "available", resetType = "codexRateLimits", expiresAt = 1_999_999_000 },
                                new { id = "c2", status = "available", resetType = "codexRateLimits", expiresAt = (long?)null }
                            }
                        },
                        rateLimitsByLimitId = new {
                            other = new { primary = new { usedPercent = 99, windowDurationMins = 10080, resetsAt = 2_000_000_000 } },
                            codex = new {
                                primary = new { usedPercent = 25, windowDurationMins = 300, resetsAt = 2_000_000_100 },
                                secondary = new { usedPercent = 40, windowDurationMins = 10080, resetsAt = 2_000_000_200 }
                            }
                        }
                    },
                    "usage-weekly-only-0177" => new {
                        ordinaryUsageAllowed = true,
                        accountId = "ws-pro-0177",
                        rateLimitUpsell = (object?)null,
                        rateLimitResetCredits = new {
                            availableCount = 2,
                            credits = new object[] {
                                new {
                                    id = "c-0177",
                                    resetType = "codexRateLimits",
                                    status = "available",
                                    grantedAt = 1_990_000_000,
                                    expiresAt = 1_999_999_000,
                                    title = "Full reset",
                                    description = "Granted reset"
                                }
                            }
                        },
                        rateLimits = new {
                            limitId = "codex",
                            limitName = (string?)null,
                            normalModelSlug = (string?)null,
                            primary = new { usedPercent = 1, windowDurationMins = 10080, resetsAt = 2_000_000_300 },
                            secondary = (object?)null,
                            credits = new { hasCredits = true, unlimited = false, balance = "45910.76" },
                            individualLimit = (object?)null,
                            spendControlReached = false,
                            planType = "pro",
                            rateLimitReachedType = (string?)null
                        },
                        rateLimitsByLimitId = new {
                            other = new { limitId = "other", primary = new { usedPercent = 95, windowDurationMins = 10080, resetsAt = 2_000_000_900 } },
                            codex = new {
                                limitId = "codex",
                                limitName = (string?)null,
                                normalModelSlug = (string?)null,
                                primary = new { usedPercent = 1, windowDurationMins = 10080, resetsAt = 2_000_000_300 },
                                secondary = (object?)null,
                                credits = new { hasCredits = true, unlimited = false, balance = "45910.76" },
                                individualLimit = (object?)null,
                                spendControlReached = false,
                                planType = "pro",
                                rateLimitReachedType = (string?)null
                            }
                        }
                    },
                    _ => new { rateLimitResetCredits = new { availableCount = 2 }, rateLimits = new {
                        primary = new { usedPercent = 33, windowDurationMins = 300, resetsAt = 2_000_000_000 },
                        secondary = new { usedPercent = 58, windowDurationMins = 10080, resetsAt = 2_000_000_000 } } }
                },
                "account/rateLimitResetCredit/consume" => scenario switch {
                    "consume-nothing" => (object)new { outcome = "nothingToReset" },
                    "consume-no-credit" => new { outcome = "noCredit" },
                    "consume-redeemed" => new { outcome = "alreadyRedeemed" },
                    _ => new { outcome = "reset" }
                },
                "account/login/start" => new { authUrl = "https://example.test/sign-in" },
                _ => new { }
            };
            if (method == "account/read" && scenario == "other-error-and-eof-line") {
                await Console.Out.WriteLineAsync(JsonSerializer.Serialize(new {
                    id = 9999,
                    error = new { code = 500, message = "unrelated" }
                }));
                await Console.Out.WriteAsync(JsonSerializer.Serialize(new { id = id.GetInt32(), result }));
                await Console.Out.FlushAsync();
                return 0;
            }
            if (method == "account/login/start" && scenario == "login") {
                await Console.Out.WriteLineAsync(JsonSerializer.Serialize(new { method = "account/login/completed", @params = new { success = true } }));
            }
            await Console.Out.WriteLineAsync(JsonSerializer.Serialize(new { id = id.GetInt32(), result }));
            await Console.Out.FlushAsync();
        }
        return 0;
    }
}
