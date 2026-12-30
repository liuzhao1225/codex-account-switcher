using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using Microsoft.Win32.SafeHandles;

namespace CodexAccountSwitcher.Core;

public sealed record DesktopInstallation(string Executable, string? AppUserModelId = null);

public sealed class DesktopController(Func<CancellationToken, Task<DesktopInstallation>> discover, bool allowMissingInstallation = false)
{
    private const int ErrorInsufficientBuffer = 122;
    private const int ErrorSuccess = 0;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetApplicationUserModelId(SafeProcessHandle process, ref uint length, StringBuilder? appUserModelId);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern SafeProcessHandle OpenProcess(uint desiredAccess, [MarshalAs(UnmanagedType.Bool)] bool inheritHandle, int processId);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool QueryFullProcessImageNameW(SafeProcessHandle process, uint flags, StringBuilder filename, ref uint size);

    public static async Task<DesktopInstallation> DiscoverAsync(CancellationToken ct = default)
    {
        // The Store package executable may be named ChatGPT.exe. Discover from the manifest;
        // process-name matching alone can close unrelated apps or a codex.exe CLI.
        const string script = "[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false); $p = Get-AppxPackage -Name OpenAI.Codex | Select-Object -First 1; if ($p) { [xml]$m = Get-Content -LiteralPath (Join-Path $p.InstallLocation 'AppxManifest.xml'); $a = @($m.Package.Applications.Application)[0]; @{ executable = (Join-Path $p.InstallLocation $a.Executable); appId = ($p.PackageFamilyName + '!' + $a.Id) } | ConvertTo-Json -Compress }";
        var powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "WindowsPowerShell", "v1.0", "powershell.exe");
        var info = new ProcessStartInfo(powershell) { UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardOutput = true, RedirectStandardError = true, StandardOutputEncoding = Encoding.UTF8 };
        info.ArgumentList.Add("-NoProfile"); info.ArgumentList.Add("-NonInteractive");
        info.ArgumentList.Add("-Command"); info.ArgumentList.Add(script);
        using var process = Process.Start(info) ?? throw new IOException("Could not inspect the Codex Desktop installation.");
        var output = process.StandardOutput.ReadToEndAsync(ct);
        var errors = process.StandardError.ReadToEndAsync(ct);
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(TimeSpan.FromSeconds(15));
        try { await process.WaitForExitAsync(timeout.Token); }
        catch { if (!process.HasExited) process.Kill(entireProcessTree: true); throw; }
        var json = await output; await errors;
        if (process.ExitCode != 0) throw new IOException("Could not inspect the Codex Desktop installation.");
        if (!string.IsNullOrWhiteSpace(json))
        {
            using var document = JsonDocument.Parse(json);
            var path = document.RootElement.GetProperty("executable").GetString();
            if (path != null && File.Exists(path)) return new(path, document.RootElement.GetProperty("appId").GetString());
        }
        var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        foreach (var relative in new[] { @"Programs\Codex\Codex.exe", @"OpenAI\Codex\Codex.exe" })
        {
            var path = Path.Combine(local, relative);
            if (File.Exists(path)) return new(path);
        }
        throw new FileNotFoundException("Codex Desktop was not found. Install Codex Desktop before switching.");
    }

    private static List<TrackedProcess> FindDesktopProcesses(DesktopInstallation installation)
    {
        var result = new List<TrackedProcess>();
        foreach (var process in Process.GetProcessesByName(Path.GetFileNameWithoutExtension(installation.Executable)))
        {
            try
            {
                var pid = process.Id;
                using var queryHandle = DesktopProcessTree.OpenForQuery(pid, out var queryError);
                if (queryHandle is null)
                {
                    if (queryError != 0) throw new Win32Exception(queryError);
                    continue;
                }
                if (DesktopProcessTree.HasExited(queryHandle) || !MatchesInstallation(queryHandle, installation))
                    continue;
                // Keep queryHandle open while opening DesktopProcessAccess so the PID cannot be reused.
                if (!DesktopProcessTree.TryOpen(pid, out var tracked, out var accessError))
                    throw new IOException("Could not inspect a Desktop process before switching.", new Win32Exception(accessError));
                if (tracked is not null) result.Add(tracked);
            }
            catch (Win32Exception)
            {
                foreach (var match in result) match.Dispose();
                throw new IOException("Could not inspect a matching Desktop process. Close Codex Desktop manually before switching.");
            }
            catch (IOException)
            {
                foreach (var match in result) match.Dispose();
                throw;
            }
            catch (InvalidOperationException) { }
            finally { process.Dispose(); }
        }
        return result;
    }

    internal static bool MatchesInstallation(Process process, DesktopInstallation installation)
    {
        using var handle = OpenProcess(DesktopProcessTree.ProcessQueryLimitedInformation, false, process.Id);
        if (handle.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
        return MatchesInstallation(handle, installation);
    }

    private static bool MatchesInstallation(SafeProcessHandle handle, DesktopInstallation installation)
    {
        // AUMIDs stay stable across Store package versions; a running app can retain its old install path after an update.
        if (installation.AppUserModelId is { } expectedAppUserModelId &&
            ReadApplicationUserModelId(handle) is { } actualAppUserModelId)
            return string.Equals(actualAppUserModelId, expectedAppUserModelId, StringComparison.OrdinalIgnoreCase);

        var filename = new StringBuilder(512);
        uint length = (uint)filename.Capacity;
        if (!QueryFullProcessImageNameW(handle, 0, filename, ref length))
        {
            var err = Marshal.GetLastWin32Error();
            if (err != ErrorInsufficientBuffer)
                throw new Win32Exception(err);
            filename.EnsureCapacity(32768);
            length = (uint)filename.Capacity;
            if (!QueryFullProcessImageNameW(handle, 0, filename, ref length))
                throw new Win32Exception(Marshal.GetLastWin32Error());
        }
        return string.Equals(filename.ToString(), installation.Executable, StringComparison.OrdinalIgnoreCase);
    }

    private static string? ReadApplicationUserModelId(SafeProcessHandle handle)
    {
        uint length = 0;
        var result = GetApplicationUserModelId(handle, ref length, null);
        if (result != ErrorInsufficientBuffer || length == 0) return null;

        var value = new StringBuilder((int)length);
        result = GetApplicationUserModelId(handle, ref length, value);
        return result == ErrorSuccess ? value.ToString() : null;
    }

    public Task CloseAsync(CancellationToken cancellationToken) => CloseAsync(cancellationToken, TimeSpan.FromSeconds(30));

    internal async Task CloseAsync(CancellationToken cancellationToken, TimeSpan exitTimeout)
    {
        cancellationToken.ThrowIfCancellationRequested();
        // Store package paths are versioned, so resolve the executable for every handoff.
        DesktopInstallation installation;
        try { installation = await discover(cancellationToken); }
        catch (FileNotFoundException) when (allowMissingInstallation) { return; }
        var processes = FindDesktopProcesses(installation);
        try
        {
            if (processes.Count == 0) return;
            // Pin least-privilege handles to descendants before terminating anything:
            // restricted Desktop command runners can refuse PROCESS_ALL_ACCESS while still
            // allowing query, wait, and terminate, and an un-terminable child must abort early.
            DesktopProcessTree.IncludeDescendants(processes);
            var terminatedCount = 0;
            void TerminatePending()
            {
                for (; terminatedCount < processes.Count; terminatedCount++)
                {
                    cancellationToken.ThrowIfCancellationRequested();
                    processes[terminatedCount].Terminate();
                }
            }
            TerminatePending();
            var stopwatch = Stopwatch.StartNew();
            var pollMs = 25;
            while (true)
            {
                cancellationToken.ThrowIfCancellationRequested();
                // Catch any descendant spawned between the preflight snapshot and parent termination.
                // Pinned parent handles keep their PIDs from being recycled until exit checks finish.
                DesktopProcessTree.IncludeDescendants(processes);
                if (terminatedCount < processes.Count)
                {
                    TerminatePending();
                    continue;
                }
                if (processes.All(process => process.HasExited()))
                {
                    // Final post-exit descendant pass: all tracked parents are now dead and their PIDs remain pinned.
                    DesktopProcessTree.IncludeDescendants(processes);
                    if (terminatedCount < processes.Count)
                    {
                        TerminatePending();
                        continue;
                    }
                    if (CountRunningProcesses(installation) == 0) return;
                }
                if (stopwatch.Elapsed > exitTimeout)
                    throw new TimeoutException($"Codex Desktop or its child processes did not exit within {exitTimeout.TotalSeconds:g} seconds. Close them manually before switching; the account was not changed.");
                await Task.Delay(pollMs, cancellationToken);
                if (pollMs < 200) pollMs = Math.Min(200, pollMs * 2);
            }
        }
        catch (Exception ex) when (ex is Win32Exception or AggregateException)
        {
            throw new IOException("Could not terminate Codex Desktop and its child processes. Close them manually before switching; the account was not changed.", ex);
        }
        finally { foreach (var process in processes) process.Dispose(); }
    }

    public async Task OpenAsync(CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        DesktopInstallation installation;
        try { installation = await discover(cancellationToken); }
        catch (FileNotFoundException) when (allowMissingInstallation) { return; }
        var info = installation.AppUserModelId == null
            ? new ProcessStartInfo(installation.Executable) { UseShellExecute = true }
            : new ProcessStartInfo(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe"))
                { UseShellExecute = false, CreateNoWindow = true };
        if (installation.AppUserModelId != null) info.ArgumentList.Add("shell:AppsFolder\\" + installation.AppUserModelId);
        using var launched = Process.Start(info) ?? throw new IOException("Codex Desktop could not be opened; the selected account remains active.");
        var stopwatch = Stopwatch.StartNew();
        var pollMs = 25;
        while (stopwatch.Elapsed < TimeSpan.FromSeconds(15))
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (CountRunningProcesses(installation) > 0) return;
            await Task.Delay(pollMs, cancellationToken);
            if (pollMs < 250) pollMs = Math.Min(250, pollMs * 2);
        }
        throw new IOException("Codex Desktop did not start within 15 seconds. Open it manually; the selected account remains active.");
    }

    private static int CountRunningProcesses(DesktopInstallation installation)
    {
        var count = 0;
        foreach (var process in Process.GetProcessesByName(Path.GetFileNameWithoutExtension(installation.Executable)))
        {
            try
            {
                using var queryHandle = DesktopProcessTree.OpenForQuery(process.Id, out var queryError);
                if (queryHandle is null)
                {
                    if (queryError != 0) throw new Win32Exception(queryError);
                    continue;
                }
                if (!DesktopProcessTree.HasExited(queryHandle) && MatchesInstallation(queryHandle, installation))
                    count++;
            }
            catch (Win32Exception)
            {
                throw new IOException("Could not inspect a matching Desktop process. Close Codex Desktop manually before switching.");
            }
            catch (InvalidOperationException) { }
            finally { process.Dispose(); }
        }
        return count;
    }
}
