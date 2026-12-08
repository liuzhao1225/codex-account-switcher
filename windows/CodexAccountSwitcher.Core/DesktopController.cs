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
    private const uint ProcessQueryLimitedInformation = 0x1000;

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
            RedirectStandardOutput = true, RedirectStandardError = true, StandardOutputEncoding = System.Text.Encoding.UTF8 };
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

    private static List<Process> FindDesktopProcesses(DesktopInstallation installation)
    {
        var result = new List<Process>();
        foreach (var process in Process.GetProcessesByName(Path.GetFileNameWithoutExtension(installation.Executable)))
        {
            try
            {
                if (!process.HasExited && MatchesInstallation(process, installation))
                { result.Add(process); continue; }
            }
            catch (System.ComponentModel.Win32Exception) when (HasExited(process)) { }
            catch (System.ComponentModel.Win32Exception)
            {
                process.Dispose();
                foreach (var match in result) match.Dispose();
                throw new IOException("Could not inspect a matching Desktop process. Close Codex Desktop manually before switching.");
            }
            catch (InvalidOperationException) { }
            process.Dispose();
        }
        return result;
    }

    internal static bool MatchesInstallation(Process process, DesktopInstallation installation)
    {
        using var handle = OpenProcess(ProcessQueryLimitedInformation, false, process.Id);
        if (handle.IsInvalid) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());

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
                throw new System.ComponentModel.Win32Exception(err);
            filename.EnsureCapacity(32768);
            length = (uint)filename.Capacity;
            if (!QueryFullProcessImageNameW(handle, 0, filename, ref length))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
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

    private static bool HasExited(Process process)
    {
        try { return process.HasExited; }
        catch (InvalidOperationException) { return false; }
        catch (System.ComponentModel.Win32Exception) { return false; }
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
            // Keep handles to descendants as well: Kill(true) and waiting for the root alone
            // do not guarantee its app-server children have exited before auth.json changes.
            DesktopProcessTree.IncludeDescendants(processes);
            cancellationToken.ThrowIfCancellationRequested();
            foreach (var process in processes)
            {
                cancellationToken.ThrowIfCancellationRequested();
                try { if (!process.HasExited) process.Kill(entireProcessTree: true); }
                catch (InvalidOperationException) when (process.HasExited) { }
                catch (System.ComponentModel.Win32Exception) when (process.HasExited) { }
            }
            var stopwatch = Stopwatch.StartNew();
            using var exitCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            exitCts.CancelAfter(exitTimeout);
            try
            {
                await Task.WhenAll(processes.Select(async process =>
                {
                    try { if (!process.HasExited) await process.WaitForExitAsync(exitCts.Token); }
                    catch (InvalidOperationException) when (HasExited(process)) { }
                    catch (System.ComponentModel.Win32Exception) when (HasExited(process)) { }
                }));
            }
            catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
            {
                throw new TimeoutException($"Codex Desktop or its child processes did not exit within {exitTimeout.TotalSeconds:g} seconds. Close them manually before switching; the account was not changed.");
            }
            var pollMs = 25;
            while (true)
            {
                cancellationToken.ThrowIfCancellationRequested();
                if (CountRunningProcesses(installation) == 0 && processes.All(process => process.HasExited)) return;
                if (stopwatch.Elapsed > exitTimeout)
                    throw new TimeoutException($"Codex Desktop or its child processes did not exit within {exitTimeout.TotalSeconds:g} seconds. Close them manually before switching; the account was not changed.");
                await Task.Delay(pollMs, cancellationToken);
                if (pollMs < 200) pollMs = Math.Min(200, pollMs * 2);
            }
        }
        catch (Exception ex) when (ex is System.ComponentModel.Win32Exception or AggregateException)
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
        var running = FindDesktopProcesses(installation);
        var count = running.Count;
        foreach (var process in running) process.Dispose();
        return count;
    }
}
