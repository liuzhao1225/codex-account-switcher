namespace CodexAccountSwitcher.Checks;

internal static class CheckSupport
{
    public const string CrossLangPublicKey = "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEGBuhhi2c2+6eDt/rRjGACbfpLAazsyTr2dYAWO8CJXDBA7nqXRGqB8XpDyNLUf5uet1BGlEVOma0L6rp3PqzVA==";
    public const string CrossLangManifestJson = """
        {
          "version": "0.2.1",
          "tag": "v0.2.1",
          "url": "https://github.com/amosnothing/codex-account-switcher/releases/download/v0.2.1/Codex-Account-Switcher-windows-x64.exe",
          "size": 123456,
          "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          "releaseNotesUrl": "https://github.com/amosnothing/codex-account-switcher/releases/tag/v0.2.1",
          "signature": "E8/AxxJlHg0GOr2Zv1/+7wo8HMnPRHG+YdvRYQsCjL2upOy1nZZBN+beowCyq6/xbig/ot6JhWyqzfJnv7SXOA=="
        }
        """;

    public static void Require(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }

    public static void RequireThrows<TException>(Action action, string message) where TException : Exception
    {
        try { action(); }
        catch (TException) { return; }
        throw new InvalidOperationException(message);
    }

    public static async Task UntilAsync(Func<bool> condition, int timeoutSeconds = 10, int pollMilliseconds = 50)
    {
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(timeoutSeconds));
        while (!condition()) await Task.Delay(pollMilliseconds, timeout.Token);
    }
}
