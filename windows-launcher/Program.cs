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

    private const string Phone = "rdpview-ios";
    // The IPA from before Deck and Progress shared one connection used this name for Deck.
    private const string OldDeck = "rdpview-mobile";

    private static bool IsClient(string name, string expected) =>
        string.Equals(name, expected, StringComparison.OrdinalIgnoreCase);

    private static bool IsAppSession(string client) =>
        Matches(Info.ConnectState) && Matches(Info.ClientProtocolType) && Matches(Info.ClientName, client);

    // What the last connection was, kept next to the exe: "rdp" for a desktop RDP client or the phone, else "console".
    private static string StatePath => Path.Combine(AppContext.BaseDirectory, "last-connect.txt");
    private static string Recall() => File.Exists(StatePath) ? File.ReadAllText(StatePath) : "";
    private static void Remember(string kind) => File.WriteAllText(StatePath, kind);

    // An RDP client has its own monitors, so it always gets the layout. At the console the windows are only
    // put back after an RDP or phone connection, so a layout you made by hand is left alone.
    internal static bool ShouldArrange(bool rdp, string last) => rdp || last == "rdp";

    private static bool IsPhoneSession() => IsAppSession(Phone) || IsAppSession(OldDeck);

    private static int Main(string[] args)
    {
        if (args.Contains("--self-test"))
            return IsClient("RDPVIEW-IOS", Phone) && IsClient("RDPVIEW-MOBILE", OldDeck) &&
                !IsClient("desktop", OldDeck) && !IsClient("rdpview-ios2", Phone) &&
                !IsClient(Phone, OldDeck) && !IsClient(OldDeck, Phone) && !IsClient(null, OldDeck) &&
                ShouldArrange(true, "") && ShouldArrange(false, "rdp") && !ShouldArrange(false, "console") &&
                !ShouldArrange(false, "") && WindowLayout.SelfTest() ? 0 : 1;

        if (args.Contains("--arrange")) // for a shortcut, and for testing outside an RDP session
        {
            WindowLayout.Arrange();
            return 0;
        }

        if (!IsPhoneSession())
        {
            if (!Matches(Info.ConnectState)) return 0;
            var rdp = Matches(Info.ClientProtocolType);
            if (ShouldArrange(rdp, Recall())) WindowLayout.Arrange();
            Remember(rdp ? "rdp" : "console");
            return 0;
        }

        Remember("rdp");

        using var bridge = Process.Start(Path.Combine(AppContext.BaseDirectory, "RdpViewBridge.exe"),
            "--ports=3190,3191");
        while (!bridge.WaitForExit(1000))
        {
            if (IsPhoneSession()) continue;
            bridge.Kill(entireProcessTree: true);
            bridge.WaitForExit();
            return 0;
        }
        return bridge.ExitCode;
    }
}
