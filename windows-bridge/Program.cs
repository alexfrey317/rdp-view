using System.IO.Pipes;
using System.Threading.Channels;
using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;

namespace RdpViewBridge;

internal static class WtsApi
{
    public const uint WTS_CURRENT_SESSION = 0xFFFFFFFF;
    public const uint WTS_CHANNEL_OPTION_DYNAMIC = 0x00000001;
    public const uint CHANNEL_FLAG_FIRST = 0x00000001;
    public const uint CHANNEL_FLAG_LAST = 0x00000002;
    public const int CHANNEL_PDU_HEADER_SIZE = 8;

    [DllImport("wtsapi32.dll", SetLastError = true, CharSet = CharSet.Ansi)]
    public static extern IntPtr WTSVirtualChannelOpenEx(uint sessionId, string virtualName, uint flags);

    public const int WTSVirtualFileHandle = 1;
    public const int ERROR_IO_PENDING = 997;

    [DllImport("wtsapi32.dll", SetLastError = true)]
    public static extern bool WTSVirtualChannelQuery(IntPtr channelHandle, int infoClass, out IntPtr buffer, out uint bytes);

    [DllImport("wtsapi32.dll")]
    public static extern void WTSFreeMemory(IntPtr memory);

    [DllImport("kernel32.dll")]
    public static extern IntPtr GetCurrentProcess();

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool DuplicateHandle(IntPtr sourceProcess, IntPtr source, IntPtr targetProcess,
        out IntPtr target, uint access, bool inherit, uint options);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool ReadFile(IntPtr file, IntPtr buffer, uint size, IntPtr read, IntPtr overlapped);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool GetOverlappedResult(IntPtr file, IntPtr overlapped, out uint transferred, bool wait);

    [DllImport("kernel32.dll")]
    public static extern bool CancelIoEx(IntPtr file, IntPtr overlapped);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr handle);

    [DllImport("wtsapi32.dll", SetLastError = true)]
    public static extern bool WTSVirtualChannelWrite(
        IntPtr channelHandle,
        byte[] buffer,
        uint length,
        out uint bytesWritten);

    [DllImport("wtsapi32.dll", SetLastError = true)]
    public static extern bool WTSVirtualChannelClose(IntPtr channelHandle);
}

internal enum FrameType : byte
{
    Open = 1,
    Data = 2,
    Close = 3,
}

internal static class Framing
{
    public const int HeaderSize = 9; // 1 byte type + 4 byte streamId + 4 byte payloadLen

    public static byte[] Encode(FrameType type, uint streamId, ReadOnlySpan<byte> payload)
    {
        var buf = new byte[HeaderSize + payload.Length];
        buf[0] = (byte)type;
        BinaryPrimitives.WriteUInt32BigEndian(buf.AsSpan(1, 4), streamId);
        BinaryPrimitives.WriteUInt32BigEndian(buf.AsSpan(5, 4), (uint)payload.Length);
        payload.CopyTo(buf.AsSpan(HeaderSize));
        return buf;
    }

    public static bool TryDecode(ReadOnlySpan<byte> data, out FrameType type, out uint streamId, out ReadOnlySpan<byte> payload)
    {
        type = default;
        streamId = 0;
        payload = default;
        if (data.Length < HeaderSize) return false;
        var len = BinaryPrimitives.ReadUInt32BigEndian(data.Slice(5, 4));
        if (data.Length < HeaderSize + len) return false;
        type = (FrameType)data[0];
        streamId = BinaryPrimitives.ReadUInt32BigEndian(data.Slice(1, 4));
        payload = data.Slice(HeaderSize, (int)len);
        return true;
    }
}

internal sealed class BridgeSession : IDisposable
{
    private readonly IntPtr _channel;
    private readonly HashSet<int> _allowedPorts;
    private readonly ConcurrentDictionary<uint, Channel<byte[]>> _streams = new();
    private readonly object _writeLock = new();
    private readonly CancellationTokenSource _cts = new();
    private readonly long _opened = Stopwatch.GetTimestamp();
    private bool _firstMessage = true;

    public BridgeSession(IntPtr channel, HashSet<int> allowedPorts)
    {
        _channel = channel;
        _allowedPorts = allowedPorts;
    }

    // Session timings and failures only. Never requests or page content.
    private static readonly string LogPath = Path.Combine(AppContext.BaseDirectory, "bridge.log");

    internal static void Trace(string line)
    {
        try
        {
            lock (LogPath)
            {
                if (new FileInfo(LogPath) is { Exists: true, Length: > 65536 }) File.Delete(LogPath);
                File.AppendAllText(LogPath, $"{DateTime.Now:HH:mm:ss.fff} {line}\n");
            }
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    // WTSVirtualChannelRead fails with ERROR_IO_INCOMPLETE as soon as another thread writes to the
    // channel, and calling it again starts a second read into the same buffer. So read the channel's
    // file handle directly, one overlapped read at a time. Writes keep using the channel handle.
    public void Run(Func<bool> active)
    {
        if (!WtsApi.WTSVirtualChannelQuery(_channel, WtsApi.WTSVirtualFileHandle, out var info, out _))
        {
            Trace($"channel query error {Marshal.GetLastWin32Error()}");
            return;
        }
        var self = WtsApi.GetCurrentProcess();
        // The queried handle belongs to the channel. Read from a duplicate.
        bool duplicated = WtsApi.DuplicateHandle(self, Marshal.ReadIntPtr(info), self, out var file, 0, false, 2);
        WtsApi.WTSFreeMemory(info);
        if (!duplicated)
        {
            Trace($"channel duplicate error {Marshal.GetLastWin32Error()}");
            return;
        }

        const int Size = 65536;
        using var done = new ManualResetEvent(false);
        // The kernel writes here while the read is pending, so it must not move.
        var buffer = Marshal.AllocHGlobal(Size);
        var overlapped = Marshal.AllocHGlobal(Marshal.SizeOf<NativeOverlapped>());
        try
        {
            var chunk = new byte[Size];
            using var message = new MemoryStream();
            var lastCheck = Stopwatch.GetTimestamp();
            while (true)
            {
                if (Stopwatch.GetElapsedTime(lastCheck).TotalMilliseconds >= 250)
                {
                    if (!active()) return;
                    lastCheck = Stopwatch.GetTimestamp();
                }
                done.Reset();
                Marshal.StructureToPtr(
                    new NativeOverlapped { EventHandle = done.SafeWaitHandle.DangerousGetHandle() }, overlapped, false);
                bool started = WtsApi.ReadFile(file, buffer, Size, IntPtr.Zero, overlapped) ||
                    Marshal.GetLastWin32Error() == WtsApi.ERROR_IO_PENDING;
                while (started && !done.WaitOne(250))
                {
                    if (active()) continue;
                    // Drain the cancelled read before freeing the native buffers.
                    WtsApi.CancelIoEx(file, overlapped);
                    WtsApi.GetOverlappedResult(file, overlapped, out _, true);
                    return;
                }
                if (!started || !WtsApi.GetOverlappedResult(file, overlapped, out var read, true))
                {
                    var err = Marshal.GetLastWin32Error();
                    Trace($"channel read error {err}");
                    Console.WriteLine($"[bridge] channel closed (win32 err={err})");
                    break;
                }
                if (read < WtsApi.CHANNEL_PDU_HEADER_SIZE) continue;
                Marshal.Copy(buffer, chunk, 0, (int)read);
                // Each read is one chunk of a message: a header with first and last flags, then data.
                var flags = BinaryPrimitives.ReadUInt32LittleEndian(chunk.AsSpan(4, 4));
                if ((flags & WtsApi.CHANNEL_FLAG_FIRST) != 0) message.SetLength(0);
                message.Write(chunk, WtsApi.CHANNEL_PDU_HEADER_SIZE, (int)read - WtsApi.CHANNEL_PDU_HEADER_SIZE);
                if ((flags & WtsApi.CHANNEL_FLAG_LAST) != 0)
                {
                    HandleMessage(message.ToArray());
                    message.SetLength(0);
                }
            }
        }
        finally
        {
            WtsApi.CloseHandle(file);
            Marshal.FreeHGlobal(overlapped);
            Marshal.FreeHGlobal(buffer);
        }
    }

    internal void HandleMessage(byte[] raw)
    {
        if (!Framing.TryDecode(raw, out var type, out var streamId, out var payload))
        {
            Trace($"undecodable message {raw.Length}");
            return;
        }

        if (_firstMessage && _channel != IntPtr.Zero)
        {
            _firstMessage = false;
            Trace($"first message after {Stopwatch.GetElapsedTime(_opened).TotalMilliseconds:F0} ms");
        }
        switch (type)
        {
            case FrameType.Open:
                var portText = Encoding.UTF8.GetString(payload).Trim();
                int port = 0;
                if (portText != "relay" && (!int.TryParse(portText, out port) || !_allowedPorts.Contains(port)))
                {
                    Console.WriteLine($"[bridge] rejected stream {streamId} -> port '{portText}'");
                    SendFrame(FrameType.Close, streamId, ReadOnlySpan<byte>.Empty);
                    return;
                }
                // Accept the first request even if the loopback connect is still pending.
                var requests = Channel.CreateBounded<byte[]>(128);
                if (_streams.TryAdd(streamId, requests))
                    _ = RelayAsync(streamId, port, requests, _cts.Token);
                break;

            case FrameType.Data:
                if (_streams.TryGetValue(streamId, out var queue) && !queue.Writer.TryWrite(payload.ToArray()))
                    queue.Writer.TryComplete();
                break;

            case FrameType.Close:
                if (_streams.TryGetValue(streamId, out var stream))
                    stream.Writer.TryComplete();
                break;
        }
    }

    private async Task RelayAsync(uint id, int port, Channel<byte[]> requests, CancellationToken token)
    {
        using var pipe = port == 0 ? new NamedPipeClientStream(".", ChromeHost.PipeName,
            PipeDirection.InOut, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly) : null;
        using var client = port == 0 ? null : new TcpClient { NoDelay = true };
        using var stop = CancellationTokenSource.CreateLinkedTokenSource(token);
        try
        {
            stop.CancelAfter(TimeSpan.FromSeconds(3));
            if (pipe != null) await pipe.ConnectAsync(stop.Token);
            else await client!.ConnectAsync(System.Net.IPAddress.Loopback, port, stop.Token);
            stop.CancelAfter(Timeout.Infinite);
            Stream net = (Stream?)pipe ?? client!.GetStream();
            var send = WriteRequestsAsync(requests.Reader, net, stop.Token);
            var receive = ReadResponsesAsync(id, net, stop.Token);
            await Task.WhenAny(send, receive);
            stop.Cancel();
            await Task.WhenAll(send, receive);
        }
        catch (Exception ex) when (ex is IOException or SocketException or OperationCanceledException or UnauthorizedAccessException)
        {
            // A closed or unreachable service ends just this stream.
        }
        finally
        {
            requests.Writer.TryComplete();
            _streams.TryRemove(id, out _);
            SendFrame(FrameType.Close, id, []);
        }
    }

    private static async Task WriteRequestsAsync(ChannelReader<byte[]> reader, Stream net, CancellationToken token)
    {
        await foreach (var chunk in reader.ReadAllAsync(token))
            await net.WriteAsync(chunk, token);
    }

    private async Task ReadResponsesAsync(uint id, Stream net, CancellationToken token)
    {
        var buffer = new byte[16384];
        while (true)
        {
            int count = await net.ReadAsync(buffer, token);
            if (count == 0) return;
            SendFrame(FrameType.Data, id, buffer.AsSpan(0, count));
        }
    }

    private void SendFrame(FrameType type, uint streamId, ReadOnlySpan<byte> payload)
    {
        if (_channel == IntPtr.Zero) return; // self-test
        var frame = Framing.Encode(type, streamId, payload);
        lock (_writeLock)
        {
            if (_cts.IsCancellationRequested) return;
            if (!WtsApi.WTSVirtualChannelWrite(_channel, frame, (uint)frame.Length, out var written) || written != frame.Length)
                Trace($"write {type} {written}/{frame.Length} error {Marshal.GetLastWin32Error()}");
        }
    }

    public void Dispose()
    {
        _cts.Cancel();
        lock (_writeLock)
        {
            if (_channel != IntPtr.Zero) WtsApi.WTSVirtualChannelClose(_channel);
        }
        _cts.Dispose();
    }
}

public static class Bridge
{
    public static void TraceQualification(TimeSpan elapsed) =>
        BridgeSession.Trace($"launcher qualified in {elapsed.TotalMilliseconds:F0} ms");

    private const string ChannelName = "rdpview";
    private static int RetryDelay(int failures) => Math.Min(1000, 50 << Math.Min(failures, 5));

    public static int RunRelay()
    {
        // Reserve the session before Chrome asks for approval, including on double-launch.
        using var instance = new Mutex(false, @"Local\RDPView.Relay.Host", out var first);
        return first ? ChromeHost.Run().GetAwaiter().GetResult() : 0;
    }

    public static int Main(string[] args)
    {
        if (args is ["--relay"])
            return RunRelay();

        if (args.Contains("--self-test"))
        {
            return RunSelfTest();
        }

        Serve(ParseAllowedPorts(args), () => true);
        return 0;
    }

    public static void Serve(HashSet<int> ports, Func<bool> active)
    {

        var failures = 0;
        var start = Stopwatch.GetTimestamp();
        BridgeSession.Trace("opening channel");
        while (active())
        {
            var attempt = Stopwatch.GetTimestamp();
            var handle = WtsApi.WTSVirtualChannelOpenEx(
                WtsApi.WTS_CURRENT_SESSION,
                ChannelName,
                WtsApi.WTS_CHANNEL_OPTION_DYNAMIC);

            if (handle == IntPtr.Zero)
            {
                int error = Marshal.GetLastWin32Error();
                int delay = RetryDelay(failures++);
                if (failures <= 6 || failures % 60 == 0)
                    BridgeSession.Trace($"open {failures} error {error} after {Stopwatch.GetElapsedTime(attempt).TotalMilliseconds:F0} ms, retry in {delay} ms");
                Thread.Sleep(delay);
                continue;
            }

            Console.WriteLine($"[bridge] attached to DVC '{ChannelName}'");
            BridgeSession.Trace($"attached, retries {failures}, open {Stopwatch.GetElapsedTime(attempt).TotalMilliseconds:F0} ms, total {Stopwatch.GetElapsedTime(start).TotalMilliseconds:F0} ms");
            using (var session = new BridgeSession(handle, ports))
            {
                if (!active()) return;
                session.Run(active);
            }
            Thread.Sleep(500);
            start = Stopwatch.GetTimestamp();
            failures = 0;
        }
    }

    private static HashSet<int> ParseAllowedPorts(string[] args)
    {
        var set = new HashSet<int>();
        foreach (var arg in args)
        {
            if (arg.StartsWith("--ports=", StringComparison.OrdinalIgnoreCase))
            {
                foreach (var p in arg["--ports=".Length..].Split(',', StringSplitOptions.RemoveEmptyEntries))
                {
                    if (int.TryParse(p.Trim(), out var port) && port is > 0 and <= 65535)
                    {
                        set.Add(port);
                    }
                }
            }
        }
        if (set.Count == 0)
        {
            set.Add(3190); // Progress default
        }
        return set;
    }

    private static int RunSelfTest()
    {
        if (!Enumerable.Range(0, 8).Select(RetryDelay).SequenceEqual(new[] { 50, 100, 200, 400, 800, 1000, 1000, 1000 }))
            return 1;
        var payload = Encoding.UTF8.GetBytes("3190");
        var encoded = Framing.Encode(FrameType.Open, 42, payload);
        if (!Framing.TryDecode(encoded, out var type, out var id, out var decoded))
        {
            Console.Error.WriteLine("self-test failed: decode returned false");
            return 1;
        }
        if (type != FrameType.Open || id != 42 || !decoded.SequenceEqual(payload))
        {
            Console.Error.WriteLine("self-test failed: roundtrip mismatch");
            return 1;
        }
        using var listener = new TcpListener(System.Net.IPAddress.Loopback, 0);
        listener.Start();
        int port = ((System.Net.IPEndPoint)listener.LocalEndpoint).Port;
        using var session = new BridgeSession(IntPtr.Zero, new HashSet<int> { port });
        session.HandleMessage(Framing.Encode(FrameType.Open, 1, Encoding.ASCII.GetBytes(port.ToString())));
        session.HandleMessage(Framing.Encode(FrameType.Data, 1, "GET /app.css"u8));
        using var peer = listener.AcceptTcpClientAsync().WaitAsync(TimeSpan.FromSeconds(3)).GetAwaiter().GetResult();
        peer.ReceiveTimeout = 2000;
        var request = new byte[12];
        peer.GetStream().ReadExactly(request);
        if (!request.AsSpan().SequenceEqual("GET /app.css"u8)) return 1;
        session.HandleMessage(Framing.Encode(FrameType.Close, 1, []));
        Console.WriteLine("windows-bridge self-test passed");
        return 0;
    }
}
