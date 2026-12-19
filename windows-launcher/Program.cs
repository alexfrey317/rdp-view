using RdpViewBridge;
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

    [DllImport("wtsapi32.dll")]
    private static extern bool WTSWaitSystemEvent(nint server, uint mask, out uint flags);

    private static readonly AutoResetEvent Changed = new(false);

    private static void WatchSessions()
    {
        const uint connect = 0x08, disconnect = 0x10, stateChange = 0x80;
        while (WTSWaitSystemEvent(0, connect | disconnect | stateChange, out _))
            Changed.Set();
    }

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

    private static bool IsPhoneSession() => IsAppSession(Phone) || IsAppSession(OldDeck);

    private static int Main(string[] args)
    {
        if (args.Contains("--self-test"))
            return IsClient("RDPVIEW-IOS", Phone) && IsClient("RDPVIEW-MOBILE", OldDeck) &&
                !IsClient("desktop", OldDeck) && !IsClient("rdpview-ios2", Phone) &&
                !IsClient(Phone, OldDeck) && !IsClient(OldDeck, Phone) && !IsClient(null, OldDeck) ? 0 : 1;

        using var instance = new Mutex(true, @"Local\RDPViewLauncher", out var first);
        if (!first) return 0;
        bool watch = args.Contains("--watch");
        if (watch) new Thread(WatchSessions) { IsBackground = true }.Start();
        do
        {
            var start = Stopwatch.GetTimestamp();
            if (IsPhoneSession())
            {
                Bridge.TraceQualification(Stopwatch.GetElapsedTime(start));
                Bridge.Serve([3190, 3191], IsPhoneSession);
            }
            // Recheck if a notification was missed or session details were still changing.
            if (watch) Changed.WaitOne(1000);
        }
        while (watch);
        return 0;
    }
}
