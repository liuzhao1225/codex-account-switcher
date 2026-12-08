using System.IO.Compression;
using System.Reflection;
using System.Security.Cryptography;

namespace CodexAccountSwitcher.Core;

public static class HostRuntime
{
    public static string Resolve(Assembly application)
    {
        if (Environment.GetEnvironmentVariable("CODEX_SWITCHER_HOST_PATH") is { Length: > 0 } development)
            return Path.GetFullPath(development);
        using var resource = application.GetManifestResourceStream("SwitcherRuntime.zip")
            ?? throw new FileNotFoundException("The shared Swift runtime is missing. Build with scripts/package-windows.ps1.");
        var root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Codex Account Switcher Runtime");
        if (resource.CanSeek) {
            resource.Position = 0;
            return EnsureExtracted(resource, root);
        }
        using var payload = new MemoryStream();
        resource.CopyTo(payload);
        payload.Position = 0;
        return EnsureExtracted(payload, root);
    }

    internal static string EnsureExtracted(Stream payload, string root)
    {
        var digest = Convert.ToHexString(SHA256.HashData(payload));
        payload.Position = 0;
        SecureFiles.CreatePrivateDirectory(root);
        var destination = Path.Combine(root, digest);
        var host = Path.Combine(destination, "SwitcherHost.exe");
        SecureFiles.CreatePrivateDirectory(destination);
        using var archive = new ZipArchive(payload, ZipArchiveMode.Read);
        foreach (var entry in archive.Entries) {
            if (entry.FullName != entry.Name || entry.Name is "." or ".." || string.IsNullOrEmpty(entry.Name))
                throw new IOException("Invalid runtime archive entry.");
            var file = Path.Combine(destination, entry.Name);
            SecureFiles.RejectLinks(file);
            if (MatchesExtractedFile(file, entry)) continue;
            using var bytes = new MemoryStream(entry.Length > 0 && entry.Length <= int.MaxValue ? (int)entry.Length : 0);
            using (var input = entry.Open()) input.CopyTo(bytes);
            SecureFiles.AtomicWrite(file, bytes.ToArray());
        }
        if (!File.Exists(host)) throw new IOException("The runtime archive has no Swift host.");
        CleanupStaleRuntimes(root, digest);
        return host;
    }

    private static bool MatchesExtractedFile(string file, ZipArchiveEntry entry)
    {
        var info = new FileInfo(file);
        if (!info.Exists || info.Length != entry.Length) return false;
        if (entry.Length == 0) return true;
        using var existing = File.OpenRead(file);
        using var expected = entry.Open();
        return SHA256.HashData(existing).AsSpan().SequenceEqual(SHA256.HashData(expected));
    }

    private static void CleanupStaleRuntimes(string root, string activeDigest)
    {
        try {
            foreach (var directory in Directory.EnumerateDirectories(root)) {
                if (string.Equals(Path.GetFileName(directory), activeDigest, StringComparison.OrdinalIgnoreCase)) continue;
                try { SecureFiles.DeleteOwnedDirectory(root, directory); } catch { /* May be in use by an exiting instance. */ }
            }
        } catch { }
    }
}
