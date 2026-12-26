using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

// The Windows tray may turn CloseMainWindow into Hide. Use a non-forced
// Restart Manager request for one verified, newly started Store app only.
public static class CodexLaunchGuard
{
    // Use the same Windows application identity as the pinned icon. Launching by
    // the execution alias can give the web runtime a different profile name.
    public const string AppId = "OpenAI.Codex_2p2nqsd0c76g0!App";
    [ComImport, Guid("45BA127D-10A8-46EA-8AB7-56EA9078943C")]
    private class ApplicationActivationManager { }
    [ComImport, Guid("2E941141-7F97-4756-BA1D-9DECDE894A3D")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IApplicationActivationManager {
        [PreserveSig]
        int ActivateApplication([MarshalAs(UnmanagedType.LPWStr)] string id,
            [MarshalAs(UnmanagedType.LPWStr)] string arguments, uint options, out uint pid);
    }
    private static readonly Lazy<IApplicationActivationManager> activation =
        new Lazy<IApplicationActivationManager>(() => (IApplicationActivationManager)new ApplicationActivationManager());

    public static void CheckActivation() { _ = activation.Value; }

    public static uint LaunchStoreApp(int port)
    {
        if (port < 1024 || port > 65535) throw new ArgumentOutOfRangeException(nameof(port));
        var args = "--remote-debugging-address=127.0.0.1 --remote-debugging-port=" + port;
        int result = activation.Value.ActivateApplication(AppId, args, 0, out uint pid);
        Marshal.ThrowExceptionForHR(result);
        return pid;
    }

    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    private struct Instance { public int Pid; public long Created; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode, Pack = 4)]
    private struct AppInfo
    {
        public Instance Process;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string Name;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string Service;
        public uint Type, Status, Session, Restartable;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct InputStamp { public uint Size, Tick; }

    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
    private static extern int RmStartSession(out uint session, uint flags, StringBuilder key);
    [DllImport("rstrtmgr.dll")]
    private static extern int RmRegisterResources(uint session, uint fileCount, IntPtr files,
        uint count, ref Instance app, uint serviceCount, IntPtr services);
    [DllImport("rstrtmgr.dll")]
    private static extern int RmGetList(uint session, out uint needed, ref uint count,
        out AppInfo info, out uint rebootReasons);
    [DllImport("rstrtmgr.dll")]
    private static extern int RmShutdown(uint session, uint flags, IntPtr callback);
    [DllImport("rstrtmgr.dll")]
    private static extern int RmEndSession(uint session);
    [DllImport("user32.dll")]
    private static extern bool GetLastInputInfo(ref InputStamp stamp);
    [StructLayout(LayoutKind.Sequential)]
    private struct Point { public int X, Y; }
    [DllImport("user32.dll")]
    private static extern bool GetCursorPos(out Point point);
    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")]
    private static extern short GetAsyncKeyState(int button);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetClassName(IntPtr hwnd, StringBuilder name, int capacity);
    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")]
    private static extern bool IsWindowEnabled(IntPtr hwnd);
    [DllImport("user32.dll")]
    private static extern bool EnumWindows(WindowVisitor visitor, IntPtr state);
    private delegate bool WindowVisitor(IntPtr hwnd, IntPtr state);

    // Store production tray identity, shared by the native and enhanced launches.
    private static readonly Guid TrayGuid = new Guid("e5768d8b-6936-4f45-b1ad-4c5fb414cb35");
    [StructLayout(LayoutKind.Sequential)]
    private struct TrayIdentifier {
        public uint Size;
        public IntPtr Window;
        public uint Id;
        public Guid Guid;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct TrayRect { public int Left, Top, Right, Bottom; }
    [DllImport("shell32.dll")]
    private static extern int Shell_NotifyIconGetRect(ref TrayIdentifier icon, out TrayRect rect);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern uint RegisterWindowMessage(string message);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern bool PostMessage(IntPtr hwnd, uint message, IntPtr wparam, IntPtr lparam);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr FindWindowEx(IntPtr parent, IntPtr after, string className, string title);
    private const string TrayClass = "OwlElectron_NotifyIconHostWindow";

    public static string TrayState() {
        var icon = new TrayIdentifier { Size = (uint)Marshal.SizeOf<TrayIdentifier>(), Guid = TrayGuid };
        int result = Shell_NotifyIconGetRect(ref icon, out var bounds);
        // The shell can return S_FALSE and the overflow button's coordinates.
        if (result >= 0 && bounds.Right > bounds.Left && bounds.Bottom > bounds.Top)
            return "registered";
        return result == unchecked((int)0x80004005) ? "missing" : "unknown";
    }

    private static IntPtr TrayHost(int pid) {
        var name = new StringBuilder(100);
        IntPtr host = IntPtr.Zero;
        bool ok = EnumWindows((hwnd, unused) => {
            GetWindowThreadProcessId(hwnd, out uint owner);
            if (owner != pid || IsWindowVisible(hwnd)) return true;
            if (GetClassName(hwnd, name, name.Capacity) == 0 ||
                name.ToString() != TrayClass) return true;
            if (host != IntPtr.Zero) return false;
            host = hwnd;
            return true;
        }, IntPtr.Zero);
        return ok ? host : IntPtr.Zero;
    }

    // A forwarded click normally never creates a second tray host. Use this
    // cheap signal to avoid polling command lines while the session is active.
    public static int OtherTrayOwner(int pid) {
        IntPtr hwnd = IntPtr.Zero;
        int other = 0;
        bool found = false;
        for (int i = 0; i < 16; i++) {
            hwnd = FindWindowEx(IntPtr.Zero, hwnd, TrayClass, null);
            if (hwnd == IntPtr.Zero) return found ? other : 0;
            GetWindowThreadProcessId(hwnd, out uint owner);
            if (owner == pid) found = true;
            else if (other == 0) other = (int)owner;
            else return 0;
        }
        return 0;
    }

    // Ask only this app's own hidden tray host to rebuild its icon. No broadcast,
    // Explorer restart, synthetic input, or replacement icon owned by GPTBubble.
    public static string RequestTrayRefresh(Process app, string storeExe, long created) {
        using var current = Process.GetCurrentProcess();
        if (app.HasExited || app.SessionId != current.SessionId ||
            app.StartTime.ToFileTimeUtc() != created ||
            !app.ProcessName.Equals("ChatGPT", StringComparison.OrdinalIgnoreCase) ||
            !app.MainModule.FileName.Equals(storeExe, StringComparison.OrdinalIgnoreCase)) return "identity";
        var host = TrayHost(app.Id);
        if (host == IntPtr.Zero) return "no-host";
        var state = TrayState();
        if (state != "missing") return state;
        uint message = RegisterWindowMessage("TaskbarCreated");
        if (message == 0 || app.HasExited || TrayHost(app.Id) != host) return "changed";
        return PostMessage(host, message, IntPtr.Zero, IntPtr.Zero) ? "requested" : "unavailable";
    }

    [DllImport("wtsapi32.dll", CharSet = CharSet.Unicode)]
    private static extern bool WTSQuerySessionInformationW(IntPtr server, int session, int query,
        out IntPtr buffer, out int length);
    [DllImport("wtsapi32.dll")]
    private static extern void WTSFreeMemory(IntPtr memory);

    public static DateTime LogonUtc()
    {
        // WTSSessionInfo (24): WTSINFOW ends with LogonTime, CurrentTime.
        if (!WTSQuerySessionInformationW(IntPtr.Zero, -1, 24, out var data, out var size))
            return DateTime.MinValue;
        try {
            if (size < 16) return DateTime.MinValue;
            long time = Marshal.ReadInt64(data, size - 16);
            return time > 0 ? DateTime.FromFileTimeUtc(time) : DateTime.MinValue;
        } catch (ArgumentOutOfRangeException) { return DateTime.MinValue; }
        finally { WTSFreeMemory(data); }
    }

    // Strict time-only guard for simultaneous logon and duplicate launches.
    public static long IdleMilliseconds()
    {
        var state = new InputStamp { Size = (uint)Marshal.SizeOf<InputStamp>() };
        return GetLastInputInfo(ref state) ? (long)unchecked((uint)Environment.TickCount - state.Tick) : -1;
    }

    // Only the first discovery pass gets a real WTS logon time. Both starts
    // must be in that same login period. All other paths keep the short limit.
    public const int NormalLimitMs = 6000;
    public static int LaunchLimitMs(DateTime birth, DateTime watcher, DateTime logon)
    {
        if (logon == DateTime.MinValue || birth < logon || watcher < logon ||
            (watcher - logon).TotalSeconds > 90 || (birth - logon).TotalSeconds > 90)
            return NormalLimitMs;
        return 45000;
    }

    // Only for a single eligible launch. Observe from before the window appears
    // through the potentially slow runtime, CIM and Restart Manager checks.
    // Keep just two consecutive samples in memory. No hooks or keyboard data.
    public sealed class LaunchActivity : IDisposable
    {
        private readonly int pid;
        private readonly long created;
        private readonly long deadline;
        internal readonly int LimitMs;
        private readonly bool requireIdle;
        public DateTime UntilUtc { get; }
        public bool IsLogon => LimitMs > NormalLimitMs;
        private readonly object gate = new object();
        private readonly System.Threading.Timer timer;
        private Point previous;
        private uint lastTick;
        private long lastPoll;
        private string veto;
        private bool stopped;

        public LaunchActivity(Process app) : this(app, DateTime.MinValue, DateTime.MinValue) { }

        public LaunchActivity(Process app, DateTime watcher, DateTime logon) : this(app, watcher, logon, false) { }

        public LaunchActivity(Process app, DateTime watcher, DateTime logon, bool requireIdle)
        {
            pid = app.Id;
            created = app.StartTime.ToFileTimeUtc();
            var birth = DateTime.FromFileTimeUtc(created);
            LimitMs = LaunchLimitMs(birth, watcher, logon);
            UntilUtc = birth.AddMilliseconds(LimitMs);
            this.requireIdle = requireIdle || birth < watcher;
            var stamp = new InputStamp { Size = (uint)Marshal.SizeOf<InputStamp>() };
            lastPoll = Environment.TickCount64;
            if (!GetLastInputInfo(ref stamp) || !GetCursorPos(out previous))
                veto = "input-unavailable";
            lastTick = stamp.Tick;
            // If we missed the window transition, do not assume earlier input
            // was harmless. Never adopt a window the user may already be using.
            var age = (DateTime.UtcNow - birth).TotalMilliseconds;
            deadline = lastPoll + LimitMs - (long)Math.Ceiling(age);
            if ((this.requireIdle || MainWindows(pid) != 0) && unchecked((uint)Environment.TickCount - lastTick) < age)
                veto = "input-before-observation";
            timer = new System.Threading.Timer(_ => Poll(), null, 0, 20);
        }

        internal static bool Interacted(bool foreground, bool button, bool newInput, bool moved, long gap)
        {
            // Stationary input includes typing, scrolling and short clicks.
            // Do not classify a long gap with intervening input as mere motion.
            return foreground && (button || (newInput && (!moved || gap > 80)));
        }

        private void Poll()
        {
            lock (gate) {
                if (stopped || veto != null) return;
                long now = Environment.TickCount64;
                if (now > deadline) { veto = "launch-expired"; return; }
                var stamp = new InputStamp { Size = (uint)Marshal.SizeOf<InputStamp>() };
                if (!GetLastInputInfo(ref stamp) || !GetCursorPos(out var point)) {
                    veto = "input-unavailable";
                    return;
                }
                GetWindowThreadProcessId(GetForegroundWindow(), out uint active);
                bool foreground = active == pid;
                // Only the pressed state of the left, right and middle mouse buttons.
                bool button = foreground && (GetAsyncKeyState(1) < 0 || GetAsyncKeyState(2) < 0 || GetAsyncKeyState(4) < 0);
                bool moved = point.X != previous.X || point.Y != previous.Y;
                if ((requireIdle && stamp.Tick != lastTick) ||
                    Interacted(foreground, button, stamp.Tick != lastTick, moved, now - lastPoll))
                    veto = "input-in-window";
                previous = point;
                lastTick = stamp.Tick;
                lastPoll = now;
            }
        }

        internal string Check(int id, long birth)
        {
            lock (gate) {
                if (stopped || id != pid || birth != created) return "activity-mismatch";
                Poll();
                Dispose();
                return veto;
            }
        }

        public void Dispose()
        {
            lock (gate) {
                if (stopped) return;
                stopped = true;
                timer.Dispose();
                previous = default;
            }
        }
    }

    public static int MainWindows(int pid)
    {
        int count = 0;
        var name = new StringBuilder(80);
        bool ok = EnumWindows((hwnd, unused) => {
            GetWindowThreadProcessId(hwnd, out uint owner);
            if (owner != pid || !IsWindowVisible(hwnd)) return true;
            GetClassName(hwnd, name, name.Capacity);
            if (name.ToString() == "Chrome_WidgetWin_1")
                count += IsWindowEnabled(hwnd) ? 1 : 2;
            if (name.ToString() == "#32770") count += 2;
            return true;
        }, IntPtr.Zero);
        return ok ? count : -1;
    }

    public static string RequestNewCodexExit(Process app, string storeExe, long created,
        long visibleSince, bool checkOnly, LaunchActivity activity = null)
    {
        using var current = Process.GetCurrentProcess();
        if (app.HasExited || app.SessionId != current.SessionId ||
            app.StartTime.ToUniversalTime().ToFileTimeUtc() != created ||
            !app.ProcessName.Equals("ChatGPT", StringComparison.OrdinalIgnoreCase) ||
            !app.MainModule.FileName.Equals(storeExe, StringComparison.OrdinalIgnoreCase))
            return "identity";
        var target = new Instance { Pid = app.Id, Created = created };
        int code = RmStartSession(out uint session, 0, new StringBuilder(33));
        if (code != 0) return "session-" + code;
        try {
            code = RmRegisterResources(session, 0, IntPtr.Zero, 1, ref target, 0, IntPtr.Zero);
            if (code != 0) return "register-" + code;
            // Never register files, services, the process tree, or another window's PID.
            uint count = 1;
            code = RmGetList(session, out _, ref count, out var item, out uint reboot);
            if (code != 0 || count != 1 || reboot != 0 ||
                item.Process.Pid != target.Pid || item.Process.Created != target.Created ||
                item.Session != current.SessionId || (item.Type != 1 && item.Type != 2))
                return "scope-" + code;
            if (checkOnly) return "verified-only";
            double age = (DateTime.UtcNow - DateTime.FromFileTimeUtc(created)).TotalMilliseconds;
            if (age < 0 || age > (activity?.LimitMs ?? NormalLimitMs)) return "launch-expired";
            // Never close an older window if there was input after launch,
            // including while Restart Manager was enumerating the target.
            if (age > NormalLimitMs && IdleMilliseconds() < age) return "recent-input";
            if (app.HasExited) return "already-exited";
            if (MainWindows(app.Id) != 1) return "window-changed";
            if (activity != null) {
                string veto = activity.Check(target.Pid, created);
                if (veto != null) return veto;
            } else if (IdleMilliseconds() < Math.Max(150, Environment.TickCount64 - visibleSince))
                return "recent-input";
            // Flags = 0: honor the application's veto. No forced fallback.
            code = RmShutdown(session, 0, IntPtr.Zero);
            return code == 0 ? "accepted" : "declined-" + code;
        } finally { RmEndSession(session); }
    }
}
