using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Windows.Forms;

internal static class Program
{
    [STAThread]
    private static void Main(string[] args)
    {
        if (args.Contains("--worker"))
        {
            var restrictArg = args.FirstOrDefault(arg => arg.StartsWith("--restrict-dacl=", StringComparison.Ordinal));
            if (restrictArg is not null)
            {
                var raw = restrictArg["--restrict-dacl=".Length..];
                if (raw.StartsWith("0x", StringComparison.OrdinalIgnoreCase)) raw = raw[2..];
                RestrictCurrentProcessDacl(uint.Parse(raw, NumberStyles.HexNumber, CultureInfo.InvariantCulture));
            }
            if (args.Contains("--parent")) StartWorker("--worker");
            File.WriteAllText(Path.Combine(AppContext.BaseDirectory, $"child-{Environment.ProcessId}.ready"), "ready");
            var stopFile = Path.Combine(AppContext.BaseDirectory, "stop-workers.flag");
            var deadline = Environment.TickCount64 + 60_000;
            while (!File.Exists(stopFile) && Environment.TickCount64 < deadline)
                Thread.Sleep(50);
            return;
        }
        var mode = File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "mode.txt"));
        if (mode == "tree") StartWorker("--worker --parent");
        else if (mode == "restricted-child") StartWorker("--worker --restrict-dacl=0x00101001");
        else if (mode == "no-terminate-child") StartWorker("--worker --restrict-dacl=0x00101000");
        if (mode is "headless" or "restricted-child" or "no-terminate-child")
        {
            Record("ready");
            Thread.Sleep(Timeout.Infinite);
            return;
        }
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        Application.Run(new DesktopFixture(mode));
    }

    private static void StartWorker(string arguments)
    {
        using var child = Process.Start(new ProcessStartInfo(Path.Combine(AppContext.BaseDirectory, "codex.exe"), arguments)
            { UseShellExecute = false, CreateNoWindow = true });
    }

    private static void RestrictCurrentProcessDacl(uint accessMask)
    {
        var sid = WindowsIdentity.GetCurrent().User?.Value
            ?? throw new InvalidOperationException("Windows user SID is unavailable.");
        var sddl = $"D:P(A;;0x{accessMask:X8};;;{sid})";
        if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl, 1 /* SDDL_REVISION_1 */, out var securityDescriptor, out _))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        try
        {
            if (!GetSecurityDescriptorDacl(securityDescriptor, out var present, out var dacl, out _) || !present)
                throw new Win32Exception(Marshal.GetLastWin32Error());
            var result = SetSecurityInfo(
                GetCurrentProcess(),
                6 /* SE_KERNEL_OBJECT */,
                0x00000004u | 0x80000000u /* DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION */,
                IntPtr.Zero, IntPtr.Zero, dacl, IntPtr.Zero);
            if (result != 0) throw new Win32Exception((int)result);
        }
        finally
        {
            LocalFree(securityDescriptor);
        }
    }

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")]
    private static extern IntPtr LocalFree(IntPtr hMem);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ConvertStringSecurityDescriptorToSecurityDescriptorW(
        string stringSecurityDescriptor, uint stringSDRevision, out IntPtr securityDescriptor, out uint securityDescriptorSize);
    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetSecurityDescriptorDacl(
        IntPtr pSecurityDescriptor, [MarshalAs(UnmanagedType.Bool)] out bool lpbDaclPresent,
        out IntPtr pDacl, [MarshalAs(UnmanagedType.Bool)] out bool lpbDaclDefaulted);
    [DllImport("advapi32.dll")]
    private static extern uint SetSecurityInfo(
        IntPtr handle, int objectType, uint securityInformation,
        IntPtr psidOwner, IntPtr psidGroup, IntPtr pDacl, IntPtr pSacl);

    private static void Record(string action) => File.AppendAllText(Path.Combine(AppContext.BaseDirectory, "events.txt"), action + "\n");

    private sealed class DesktopFixture : Form
    {
        private readonly string mode;
        protected override bool ShowWithoutActivation => true;

        public DesktopFixture(string mode)
        {
            this.mode = mode;
            Text = "Codex process termination test fixture";
            ClientSize = new Size(360, 90);
            FormBorderStyle = FormBorderStyle.FixedSingle;
            StartPosition = FormStartPosition.CenterScreen;
            ShowInTaskbar = true;
            if (mode == "minimized") WindowState = FormWindowState.Minimized;
        }

        protected override void OnShown(EventArgs e)
        {
            base.OnShown(e);
            Record("ready");
            if (mode == "unresponsive") Thread.Sleep(Timeout.Infinite);
        }

        protected override void OnFormClosing(FormClosingEventArgs e)
        {
            e.Cancel = true;
            Hide();
            Record("hidden");
            base.OnFormClosing(e);
        }
    }
}
