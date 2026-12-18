using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

// Puts the open windows full screen on the monitor they belong to: Deck's terminal on the left, Chrome on
// the main one, and Outlook, Teams, OneNote, Tracker and Progress on the right with Progress on top.
internal static class WindowLayout
{
    internal enum Slot { None, Left, Main, Right }

    [StructLayout(LayoutKind.Sequential)]
    internal struct Rect { public int L, T, R, B; }

    [StructLayout(LayoutKind.Sequential)]
    private struct MonitorInfo { public int Size; public Rect Monitor, Work; public uint Flags; }

    private delegate bool WindowProc(nint window, nint param);
    private delegate bool MonitorProc(nint monitor, nint dc, ref Rect rect, nint param);

    [DllImport("user32.dll")] private static extern bool EnumWindows(WindowProc proc, nint param);
    [DllImport("user32.dll")] private static extern bool EnumDisplayMonitors(nint dc, nint clip, MonitorProc proc, nint param);
    [DllImport("user32.dll")] private static extern bool GetMonitorInfoW(nint monitor, ref MonitorInfo info);
    [DllImport("user32.dll")] private static extern nint MonitorFromWindow(nint window, uint flags);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(nint window);
    [DllImport("user32.dll")] private static extern bool IsZoomed(nint window);
    [DllImport("user32.dll")] private static extern bool IsIconic(nint window);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(nint window, out Rect rect);
    [DllImport("user32.dll")] private static extern nint GetWindow(nint window, uint command);
    [DllImport("user32.dll")] private static extern int GetWindowLongW(nint window, int index);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowTextW(nint window, StringBuilder text, int max);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(nint window, out uint pid);
    [DllImport("user32.dll")] private static extern bool ShowWindow(nint window, int command);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(nint window, nint after, int x, int y, int w, int h, uint flags);
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(nint window);
    [DllImport("user32.dll")] private static extern void keybd_event(byte key, byte scan, uint flags, nint extra);
    [DllImport("dwmapi.dll")] private static extern int DwmGetWindowAttribute(nint window, int attribute, out int value, int size);

    // Which monitor a window belongs on, and its place in that monitor's stack (the last is on top).
    internal static (Slot Slot, int Order) Classify(string process, string title)
    {
        bool Has(string text) => title.Contains(text, StringComparison.OrdinalIgnoreCase);
        return process.ToLowerInvariant() switch
        {
            "windowsterminal" => (Slot.Left, 0),
            "chrome" when Has(" - Google Chrome") => (Slot.Main, 0),
            "chrome" when title.StartsWith("Progress") => (Slot.Right, 4),
            "chrome" or "workclient" when Has("Tracker") || Has("Workspace") => (Slot.Right, 3),
            "olk" or "outlook" when title.EndsWith("Outlook") => (Slot.Right, 0),
            "ms-teams" => (Slot.Right, 1),
            "onenote" => (Slot.Right, 2),
            _ => (Slot.None, 0)
        };
    }

    // Left, main and right monitor, or null unless there are exactly three with the primary in the middle.
    internal static Rect[] Roles(IReadOnlyList<Rect> monitors)
    {
        if (monitors.Count != 3) return null;
        var byX = monitors.OrderBy(m => m.L).ToArray();
        return byX[1].L == 0 && byX[1].T == 0 ? byX : null;
    }

    internal static bool SelfTest()
    {
        var three = new Rect[] { new() { L = 3840, T = 733, R = 6400, B = 2173 }, new() { R = 2560, B = 1440 },
                                 new() { L = -1920, T = 1067, B = 2147 } };
        return Classify("WindowsTerminal", "Ubuntu") == (Slot.Left, 0) &&
            Classify("chrome", "Inbox - Google Chrome - Alex") == (Slot.Main, 0) &&
            Classify("chrome", "Progress") == (Slot.Right, 4) &&
            Classify("chrome", "Workspace – Tracker") == (Slot.Right, 3) &&
            Classify("WorkClient", "Track - Tracker") == (Slot.Right, 3) &&
            Classify("olk", "Mail - Alex Frey - Outlook") == (Slot.Right, 0) &&
            Classify("ms-teams", "Chat | Microsoft Teams") == (Slot.Right, 1) &&
            Classify("ONENOTE", "Feedback Loop - OneNote") == (Slot.Right, 2) &&
            Classify("chrome", "Some other app").Slot == Slot.None &&
            Classify("notepad", "Progress").Slot == Slot.None &&
            Stranded(new Rect { L = -1700, T = 1300, R = -870, B = 1900 }, [three[1]]) &&
            !Stranded(new Rect { L = -8, T = -8, R = 1528, B = 917 }, [three[1]]) &&
            Roles(three) is [{ L: -1920 }, { L: 0 }, { L: 3840 }] &&
            Roles(three[..2]) is null &&
            Roles([three[0], three[2], new Rect { L = 7000, R = 8000 }]) is null;
    }

    public static void Arrange()
    {
        var current = WaitForMonitors();
        if (Roles(current) is not { } monitors)
        {
            Log($"skipped, {current.Count} monitors, brought back {GatherStranded(current)} stranded windows");
            return;
        }
        // The RDP client may still be moving windows around when the session reconnects, so go over them twice.
        for (var pass = 0; pass < 2; pass++)
        {
            if (pass > 0) Thread.Sleep(3000);
            var plan = Windows()
                .Select(w => (w.Handle, Rank: Classify(w.Process, w.Title)))
                .Where(w => w.Rank.Slot != Slot.None)
                .OrderBy(w => w.Rank.Order)
                .ToList();
            foreach (var (handle, rank) in plan) Place(handle, monitors[(int)rank.Slot - 1]);
            var top = plan.LastOrDefault(w => w.Rank.Slot == Slot.Right).Handle;
            var focused = top != 0 && Focus(top);
            Log($"pass {pass + 1}: focus {(focused ? "taken" : "refused")}, left {plan.Count(w => w.Rank.Slot == Slot.Left)}, " +
                $"main {plan.Count(w => w.Rank.Slot == Slot.Main)}, right {plan.Count(w => w.Rank.Slot == Slot.Right)}");
        }
    }

    // A window that is on none of the monitors cannot be reached.
    internal static bool Stranded(Rect window, IReadOnlyList<Rect> monitors) =>
        !monitors.Any(m => window.L < m.R && window.R > m.L && window.T < m.B && window.B > m.T);

    // With fewer monitors than the layout needs, at least bring windows that are off every monitor back
    // onto the first one. Minimized windows stay in the taskbar, owned windows and small ones are left alone.
    private static int GatherStranded(List<Rect> monitors)
    {
        var moved = 0;
        if (monitors.Count == 0) return moved;
        foreach (var (window, _, _) in Windows())
        {
            if (IsIconic(window) || GetWindow(window, 4) != 0 || !GetWindowRect(window, out var rect)) continue;
            if (rect.R - rect.L < 200 || rect.B - rect.T < 200 || !Stranded(rect, monitors)) continue;
            ShowWindow(window, 9); // a window maximized on a monitor that is gone would otherwise stay put
            Place(window, monitors[0]);
            moved++;
        }
        return moved;
    }

    // Waits for the RDP client's monitors to stop changing, then returns them.
    private static List<Rect> WaitForMonitors()
    {
        var last = "";
        var stable = 0;
        for (var i = 0; i < 60; i++)
        {
            var now = Monitors();
            var key = string.Join(';', now.Select(m => $"{m.L},{m.T},{m.R},{m.B}"));
            stable = key == last ? stable + 1 : 0;
            last = key;
            if (stable >= 3) return now;
            Thread.Sleep(1000);
        }
        return Monitors();
    }

    private static List<Rect> Monitors()
    {
        var found = new List<Rect>();
        EnumDisplayMonitors(0, 0, (nint _, nint _, ref Rect rect, nint _) => { found.Add(rect); return true; }, 0);
        return found;
    }

    private static List<(nint Handle, string Process, string Title)> Windows()
    {
        var found = new List<(nint, string, string)>();
        EnumWindows((window, _) =>
        {
            if (!IsWindowVisible(window) || (GetWindowLongW(window, -20) & 0x80) != 0) return true; // hidden, tool window
            if (DwmGetWindowAttribute(window, 14, out var cloaked, 4) == 0 && cloaked != 0) return true; // other desktop
            var title = new StringBuilder(256);
            if (GetWindowTextW(window, title, title.Capacity) == 0) return true;
            GetWindowThreadProcessId(window, out var pid);
            try { found.Add((window, Process.GetProcessById((int)pid).ProcessName, title.ToString())); }
            catch (Exception e) when (e is ArgumentException or InvalidOperationException or System.ComponentModel.Win32Exception) { }
            return true;
        }, 0);
        return found;
    }

    private static void Place(nint window, Rect monitor)
    {
        var info = new MonitorInfo { Size = Marshal.SizeOf<MonitorInfo>() };
        var there = GetMonitorInfoW(MonitorFromWindow(window, 2), ref info) &&
            (info.Monitor.L, info.Monitor.T) == (monitor.L, monitor.T);
        if (!(there && IsZoomed(window)))
        {
            // A minimized or maximized window will not move, so restore it first (twice if it was maximized before).
            ShowWindow(window, 9);
            if (IsZoomed(window)) ShowWindow(window, 9);
            SetWindowPos(window, 0, monitor.L + 100, monitor.T + 100, 1200, 800, 0x14); // no z-order, no activate
            ShowWindow(window, 3);
        }
        SetWindowPos(window, 0, 0, 0, 0, 0, 0x13); // to the top of its monitor's stack: no move, size or activate
    }

    private static bool Focus(nint window)
    {
        keybd_event(0x12, 0, 0, 0); // a tap on Alt lets a background process take the foreground
        keybd_event(0x12, 0, 2, 0);
        return SetForegroundWindow(window);
    }

    private static void Log(string line)
    {
        try
        {
            var path = Path.Combine(AppContext.BaseDirectory, "layout.log");
            if (File.Exists(path) && new FileInfo(path).Length > 65536) File.Delete(path);
            File.AppendAllText(path, $"{DateTime.Now:HH:mm:ss.fff} {line}\n"); // counts only, never window titles
        }
        catch (IOException) { }
    }
}
