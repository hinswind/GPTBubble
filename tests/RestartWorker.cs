using System;
using System.Windows.Forms;

// In-memory test window. Never shown, no desktop input, exits by itself even on failure.
class RestartWorker : Form {
    readonly bool veto;
    bool asked;
    public RestartWorker(bool veto) {
        this.veto = veto;
        Text = "Hidden quota test worker";
    }
    protected override void WndProc(ref Message msg) {
        if (msg.Msg == 0x10) Environment.Exit(45);
        if (msg.Msg == 0x11) { // WM_QUERYENDSESSION
            asked = true;
            msg.Result = veto ? IntPtr.Zero : new IntPtr(1);
            return;
        }
        if (msg.Msg == 0x16) { // WM_ENDSESSION
            if (asked && msg.WParam != IntPtr.Zero) Environment.Exit(42);
            msg.Result = IntPtr.Zero;
            return;
        }
        base.WndProc(ref msg);
    }
    [STAThread] static void Main(string[] args) {
        // Update simulation: the old and replacement clients are just process
        // lifetimes. Only the intermediate update worker handles Windows messages.
        if (args.Length > 0 && (args[0] == "fixture" || args[0] == "--remote-debugging-address=127.0.0.1")) {
            using (var done = new System.Threading.EventWaitHandle(false,
                System.Threading.EventResetMode.ManualReset, @"Local\GPTBubbleFixture-" + System.Diagnostics.Process.GetCurrentProcess().Id)) {
                Environment.Exit(done.WaitOne(75000) ? 0 : 46);
            }
        }
        using (var window = new RestartWorker(Array.IndexOf(args, "veto") >= 0))
        using (var timer = new Timer()) {
            var handle = window.Handle;
            timer.Interval = Array.IndexOf(args, "slow") >= 0 ? 12500 : 7500;
            timer.Tick += (s,e) => Environment.Exit(window.asked ? 43 : 44);
            timer.Start();
            Application.Run();
        }
    }
}
