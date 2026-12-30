using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace CodexAccountSwitcher.Core;

internal sealed class TrackedProcess(int id, SafeProcessHandle handle, long creationTime) : IDisposable
{
    internal int Id { get; } = id;
    internal SafeProcessHandle Handle { get; } = handle;
    internal long CreationTime { get; } = creationTime;

    internal bool HasExited() => DesktopProcessTree.HasExited(Handle);
    internal void Terminate() => DesktopProcessTree.Terminate(Handle);
    public void Dispose() => Handle.Dispose();
}

internal static class DesktopProcessTree
{
    internal const uint ProcessTerminate = 0x0001;
    internal const uint ProcessQueryLimitedInformation = 0x1000;
    internal const uint Synchronize = 0x00100000;
    internal const uint DesktopProcessAccess = ProcessQueryLimitedInformation | Synchronize | ProcessTerminate;

    private const uint WaitObject0 = 0x00000000;
    private const uint WaitTimeout = 0x00000102;
    private const int ErrorAccessDenied = 5;
    private const int ErrorInvalidParameter = 87;
    private const int ErrorNoMoreFiles = 18;

    internal static SafeProcessHandle? OpenForQuery(int pid, out int error)
    {
        error = 0;
        var handle = OpenProcess(ProcessQueryLimitedInformation | Synchronize, false, pid);
        if (!handle.IsInvalid) return handle;
        handle.Dispose();
        error = Marshal.GetLastWin32Error();
        if (error == ErrorInvalidParameter) { error = 0; return null; }
        return null;
    }

    internal static bool TryOpen(int pid, out TrackedProcess? tracked, out int error)
    {
        tracked = null;
        error = 0;
        var handle = OpenProcess(DesktopProcessAccess, false, pid);
        if (handle.IsInvalid)
        {
            handle.Dispose();
            error = Marshal.GetLastWin32Error();
            if (error == ErrorInvalidParameter || IsAlreadyExited(pid)) return true;
            return false;
        }
        try
        {
            if (HasExited(handle))
            {
                handle.Dispose();
                return true;
            }
            if (!GetProcessTimes(handle, out var creationTime, out _, out _, out _))
            {
                error = Marshal.GetLastWin32Error();
                if (HasExited(handle))
                {
                    handle.Dispose();
                    return true;
                }
                handle.Dispose();
                return false;
            }
            tracked = new TrackedProcess(pid, handle, creationTime);
            return true;
        }
        catch
        {
            handle.Dispose();
            throw;
        }
    }

    internal static bool HasExited(SafeProcessHandle handle)
    {
        var wait = WaitForSingleObject(handle, 0);
        if (wait == WaitObject0) return true;
        if (wait == WaitTimeout) return false;
        throw new Win32Exception(Marshal.GetLastWin32Error());
    }

    internal static void Terminate(SafeProcessHandle handle)
    {
        if (HasExited(handle)) return;
        if (TerminateProcess(handle, 1)) return;
        var error = Marshal.GetLastWin32Error();
        if (HasExited(handle)) return;
        if (error == ErrorAccessDenied && WaitForSingleObject(handle, 100) == WaitObject0) return;
        throw new Win32Exception(error);
    }

    // Capture only descendants of the already matched Desktop processes. A separately
    // launched CLI may use the same codex.exe as Desktop's app-server and must survive.
    internal static void IncludeDescendants(List<TrackedProcess> processes)
    {
        var children = ReadParentProcessIds().ToLookup(pair => pair.Parent, pair => pair.Id);
        var included = processes.Select(process => process.Id).ToHashSet();
        for (var index = 0; index < processes.Count; index++)
        {
            var parent = processes[index];
            if (parent.Id == Environment.ProcessId)
                throw new IOException("Codex Desktop contains the switcher process. Close Desktop manually before switching; the account was not changed.");
            if (parent.HasExited()) continue;
            foreach (var id in children[parent.Id])
            {
                if (included.Contains(id)) continue;
                if (!TryOpen(id, out var child, out var error))
                    throw new IOException("Could not inspect a Desktop child process before switching.", new Win32Exception(error));
                if (child is null) continue;
                // Parent PIDs in a snapshot can refer to an older process with a reused PID.
                if (child.CreationTime < parent.CreationTime)
                {
                    child.Dispose();
                    continue;
                }
                processes.Add(child);
                included.Add(id);
            }
        }
    }

    private static bool IsAlreadyExited(int pid)
    {
        using var probe = OpenProcess(ProcessQueryLimitedInformation | Synchronize, false, pid);
        if (probe.IsInvalid) return Marshal.GetLastWin32Error() == ErrorInvalidParameter;
        return WaitForSingleObject(probe, 0) == WaitObject0;
    }

    private static List<(int Id, int Parent)> ReadParentProcessIds()
    {
        using var snapshot = CreateToolhelp32Snapshot(2 /* TH32CS_SNAPPROCESS */, 0);
        if (snapshot.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
        var entry = new ProcessEntry { Size = (uint)Marshal.SizeOf<ProcessEntry>() };
        var result = new List<(int, int)>();
        if (!Process32FirstW(snapshot, ref entry)) throw new Win32Exception(Marshal.GetLastWin32Error());
        do { result.Add(((int)entry.ProcessId, (int)entry.ParentProcessId)); }
        while (Process32NextW(snapshot, ref entry));
        var error = Marshal.GetLastWin32Error();
        if (error != ErrorNoMoreFiles) throw new Win32Exception(error);
        return result;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct ProcessEntry
    {
        internal uint Size, Usage, ProcessId;
        internal UIntPtr DefaultHeapId;
        internal uint ModuleId, Threads, ParentProcessId;
        internal int BasePriority;
        internal uint Flags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] internal string? Executable;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern SafeProcessHandle OpenProcess(uint desiredAccess, [MarshalAs(UnmanagedType.Bool)] bool inheritHandle, int processId);
    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetProcessTimes(SafeProcessHandle process, out long creationTime, out long exitTime, out long kernelTime, out long userTime);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint WaitForSingleObject(SafeProcessHandle handle, uint milliseconds);
    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool TerminateProcess(SafeProcessHandle process, uint exitCode);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern SafeFileHandle CreateToolhelp32Snapshot(uint flags, uint processId);
    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool Process32FirstW(SafeFileHandle snapshot, ref ProcessEntry entry);
    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool Process32NextW(SafeFileHandle snapshot, ref ProcessEntry entry);
}
