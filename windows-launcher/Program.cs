using RdpViewBridge;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Serialization;

internal sealed record SessionState(
    [property: JsonPropertyName("active")] bool Active,
    [property: JsonPropertyName("last_session")] string LastSession,
    [property: JsonPropertyName("session_started_at")] DateTimeOffset? SessionStartedAt,
    [property: JsonPropertyName("updated_at")] DateTimeOffset UpdatedAt);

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

    private static readonly string StatePath = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "RDPView",
        "state.json");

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

    private static bool IsOtherActiveSession() => Matches(Info.ConnectState) && !IsPhoneSession();

    internal static SessionState NextState(SessionState prev, bool isPhone, bool isOtherActive, DateTimeOffset now)
    {
        if (isPhone)
        {
            var started = prev is { Active: true, LastSession: "rdpview", SessionStartedAt: not null }
                ? prev.SessionStartedAt
                : now;
            return new SessionState(true, "rdpview", started, now);
        }
        if (isOtherActive)
            return new SessionState(false, "desktop", null, now);
        return new SessionState(false, prev?.LastSession ?? "desktop", prev?.LastSession == "rdpview" ? prev.SessionStartedAt : null, now);
    }

    private static SessionState ReadState()
    {
        try
        {
            if (!File.Exists(StatePath)) return null;
            return JsonSerializer.Deserialize<SessionState>(File.ReadAllText(StatePath));
        }
        catch { return null; }
    }

    private static SessionState RecordState(SessionState prev, bool isPhone, bool isOtherActive)
    {
        var next = NextState(prev, isPhone, isOtherActive, DateTimeOffset.UtcNow);
        if (prev != null &&
            prev.Active == next.Active &&
            prev.LastSession == next.LastSession &&
            prev.SessionStartedAt == next.SessionStartedAt)
            return prev;
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(StatePath)!);
            var tmp = StatePath + ".tmp";
            File.WriteAllText(tmp, JsonSerializer.Serialize(next));
            File.Move(tmp, StatePath, overwrite: true);
        }
        catch { }
        return next;
    }

    private static bool SelfTestState()
    {
        var t0 = new DateTimeOffset(2026, 12, 23, 14, 0, 0, TimeSpan.Zero);
        var s1 = NextState(null, true, false, t0);
        var s2 = NextState(s1, true, false, t0.AddSeconds(30));
        var s3 = NextState(s2, false, false, t0.AddMinutes(1));
        var s4 = NextState(s3, false, true, t0.AddMinutes(2));
        var s5 = NextState(s4, false, false, t0.AddMinutes(3));
        return s1 is { Active: true, LastSession: "rdpview" } && s1.SessionStartedAt == t0 &&
            s2.SessionStartedAt == t0 &&
            s3 is { Active: false, LastSession: "rdpview" } && s3.SessionStartedAt == t0 &&
            s4 is { Active: false, LastSession: "desktop", SessionStartedAt: null } &&
            s5 is { Active: false, LastSession: "desktop", SessionStartedAt: null };
    }

    private static int Main(string[] args)
    {
        if (args.Contains("--self-test"))
            return IsClient("RDPVIEW-IOS", Phone) && IsClient("RDPVIEW-MOBILE", OldDeck) &&
                !IsClient("desktop", OldDeck) && !IsClient("rdpview-ios2", Phone) &&
                !IsClient(Phone, OldDeck) && !IsClient(OldDeck, Phone) && !IsClient(null, OldDeck) &&
                SelfTestState() ? 0 : 1;

        using var instance = new Mutex(true, @"Local\RDPViewLauncher", out var first);
        if (!first) return 0;
        bool watch = args.Contains("--watch");
        if (watch) new Thread(WatchSessions) { IsBackground = true }.Start();
        var state = ReadState();
        do
        {
            var start = Stopwatch.GetTimestamp();
            if (IsPhoneSession())
            {
                state = RecordState(state, true, false);
                Bridge.TraceQualification(Stopwatch.GetElapsedTime(start));
                // Progress, Mosaic, and Deck's older phone page for an iPhone app
                // from before it opened Mosaic.
                Bridge.Serve([3190, 3200, 3191], IsPhoneSession);
                state = RecordState(state, false, IsOtherActiveSession());
            }
            else
            {
                state = RecordState(state, false, IsOtherActiveSession());
            }
            // Recheck if a notification was missed or session details were still changing.
            if (watch) Changed.WaitOne(1000);
        }
        while (watch);
        return 0;
    }
}
