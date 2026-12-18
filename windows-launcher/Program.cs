using System.Diagnostics;
using System.Runtime.InteropServices;

internal static class Program
{
    private enum Info { ConnectState = 8, ClientName = 10, ClientProtocolType = 16 }

    [DllImport("wtsapi32.dll")]
    private static extern bool WTSQuerySessionInformationW(
        nint server, uint session, Info field, out nint buffer, out uint bytes);

    [DllImport("wtsapi32.dll")]
    private static extern void WTSFreeMemory(nint buffer);

    private static bool Matches(Info field, string expectedClient = "")
    {
        if (!WTSQuerySessionInformationW(0, uint.MaxValue, field, out var data, out var size))
            return false;
        try
        {
            return field switch
            {
                Info.ConnectState => size >= 4 && Marshal.ReadInt32(data) == 0, // WTSActive
                Info.ClientProtocolType => size >= 2 && Marshal.ReadInt16(data) == 2, // RDP
                Info.ClientName => IsClient(Marshal.PtrToStringUni(data), expectedClient),
                _ => false
            };
        }
        finally { WTSFreeMemory(data); }
    }

    private const string Progress = "rdpview-ios";
    private const string Deck = "rdpview-deck";

    private static bool IsClient(string name, string expected) =>
        string.Equals(name, expected, StringComparison.OrdinalIgnoreCase);

    private static bool IsAppSession(string client) =>
        Matches(Info.ConnectState) && Matches(Info.ClientProtocolType) && Matches(Info.ClientName, client);

    [DllImport("user32.dll")]
    private static extern bool ShowWindowAsync(nint window, int command);

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(nint window);

    private delegate bool WindowVisitor(nint window, nint context);

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(WindowVisitor visit, nint context);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(nint window);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetClassName(nint window, System.Text.StringBuilder name, int size);

    private static nint FindTerminal()
    {
        // Windows Terminal can host more than one top-level window in one process.
        var windows = new List<nint>();
        var name = new System.Text.StringBuilder(256);
        bool complete = EnumWindows((window, _) =>
        {
            if (IsWindowVisible(window) && GetClassName(window, name, name.Capacity) > 0 &&
                name.ToString() == "CASCADIA_HOSTING_WINDOW_CLASS")
                windows.Add(window);
            return true;
        }, 0);
        return complete && windows.Count == 1 ? windows[0] : 0;
    }

    private static void FocusTerminal()
    {
        var window = FindTerminal();
        if (window == 0 || !IsAppSession(Deck)) return;
        ShowWindowAsync(window, 3); // SW_MAXIMIZE
        SetForegroundWindow(window);
    }

    private static int Main(string[] args)
    {
        if (args.Contains("--check-terminal")) return FindTerminal() == 0 ? 1 : 0;
        if (args.Contains("--self-test"))
            return IsClient("RDPVIEW-IOS", Progress) && IsClient("RDPVIEW-DECK", Deck) &&
                !IsClient("desktop", Deck) && !IsClient("rdpview-ios2", Progress) &&
                !IsClient(Progress, Deck) && !IsClient(Deck, Progress) && !IsClient(null, Deck) ? 0 : 1;

        if (IsAppSession(Deck))
        {
            FocusTerminal();
            return 0;
        }
        if (!IsAppSession(Progress)) return 0;

        using var bridge = Process.Start(Path.Combine(AppContext.BaseDirectory, "RdpViewBridge.exe"),
            "--ports=3190");
        while (!bridge.WaitForExit(1000))
        {
            if (IsAppSession(Progress)) continue;
            bridge.Kill();
            bridge.WaitForExit();
            return 0;
        }
        return bridge.ExitCode;
    }
}
