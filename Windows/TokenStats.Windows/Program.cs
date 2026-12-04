using System;
using System.IO;
using System.Reflection;
using System.Threading;
using System.Windows;
using Forms = System.Windows.Forms;

namespace TokenStats.Windows;

internal static class Program
{
    [STAThread]
    public static int Main(string[] args)
    {
        bool smoke = Array.IndexOf(args, "--smoke") >= 0;
        string? fixture = smoke ? Directory.CreateTempSubdirectory("tokenstats-windows-smoke-").FullName : null;
        string suffix = smoke ? "." + Environment.ProcessId : "";
        string signalName = @"Local\TokenStats.Show" + suffix;
        using var session = new Mutex(true, @"Local\TokenStats" + suffix, out bool firstInstance);
        if (!firstInstance)
        {
            for (int attempt = 0; attempt < 20; attempt++)
            {
                if (EventWaitHandle.TryOpenExisting(signalName, out var running))
                {
                    using (running) running.Set();
                    return 0;
                }
                Thread.Sleep(50);
            }
            return 1;
        }

        using var showSignal = new EventWaitHandle(false, EventResetMode.AutoReset, signalName);
        using Stream iconData = Assembly.GetExecutingAssembly().GetManifestResourceStream("TokenStats.Windows.TokenStats.ico")!;
        using var icon = new System.Drawing.Icon(iconData);
        var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
        var dashboard = new Dashboard(fixture is null ? null : Path.Combine(fixture, "usage.sqlite")) { Icon = System.Windows.Interop.Imaging.CreateBitmapSourceFromHIcon(
            icon.Handle, Int32Rect.Empty, System.Windows.Media.Imaging.BitmapSizeOptions.FromEmptyOptions()) };
        using var tray = new Forms.NotifyIcon { Icon = icon, Text = "TokenStats", Visible = true };
        using var menu = new Forms.ContextMenuStrip();
        tray.ContextMenuStrip = menu;

        void UpdateTray()
        {
            menu.Items.Clear();
            if (dashboard.TraySummary is { } summary)
                menu.Items.Add(new Forms.ToolStripMenuItem(summary) { Enabled = false });
            menu.Items.Add(dashboard.Text("Открыть TokenStats", "Open TokenStats"), null, (_, _) => dashboard.Open());
            menu.Items.Add(dashboard.Text("Импортировать сейчас", "Import now"), null, async (_, _) => await dashboard.ScanAsync());
            menu.Items.Add(new Forms.ToolStripSeparator());
            menu.Items.Add(dashboard.Text("Выйти", "Quit"), null, (_, _) => app.Shutdown());
        }
        menu.Opening += (_, _) => UpdateTray();
        tray.MouseClick += (_, e) => { if (e.Button == Forms.MouseButtons.Left) dashboard.Open(); };
        dashboard.StatsChanged += () => tray.Text = dashboard.TraySummary is { Length: < 64 } summary ? summary : "TokenStats";
        RegisteredWaitHandle show = ThreadPool.RegisterWaitForSingleObject(showSignal,
            (_, _) => app.Dispatcher.BeginInvoke(new Action(dashboard.Open)), null, Timeout.Infinite, false);
        app.Startup += async (_, _) =>
        {
            if (smoke)
            {
                try { app.Shutdown(await dashboard.SmokeAsync() ? 0 : 1); }
                catch { app.Shutdown(1); }
                return;
            }
            if (Array.IndexOf(args, "--background") < 0) dashboard.Open();
            await dashboard.ScanAsync();
            dashboard.WatchSources();
        };
        app.Exit += (_, _) =>
        {
            tray.Visible = false;
            show.Unregister(null);
            dashboard.Dispose();
        };
        try { return app.Run(); }
        finally
        {
            if (fixture is not null)
            {
                try { Directory.Delete(fixture, recursive: true); }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
            }
        }
    }
}
