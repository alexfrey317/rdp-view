using System.Threading.Channels;
using System.Buffers.Binary;
using System.Collections.Concurrent;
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

// One read can return several channel chunks when the phone sends frames back to back.
// Each chunk has its own header: the length of the whole message, then first and last flags.
internal sealed class ChunkReader
{
    private const int MaxChunk = 1600; // CHANNEL_CHUNK_LENGTH
    private readonly MemoryStream _message = new();
    private int _remaining;

    public List<byte[]> Read(ReadOnlySpan<byte> data)
    {
        var messages = new List<byte[]>();
        while (data.Length >= WtsApi.CHANNEL_PDU_HEADER_SIZE)
        {
            int length = (int)Math.Min(BinaryPrimitives.ReadUInt32LittleEndian(data), int.MaxValue);
            var flags = BinaryPrimitives.ReadUInt32LittleEndian(data[4..]);
            data = data[WtsApi.CHANNEL_PDU_HEADER_SIZE..];
            if ((flags & WtsApi.CHANNEL_FLAG_FIRST) != 0)
            {
                _message.SetLength(0);
                _remaining = length;
            }
            int size = Math.Min(Math.Min(_remaining, MaxChunk), data.Length);
            _message.Write(data[..size]);
            _remaining -= size;
            data = data[size..];
            if ((flags & WtsApi.CHANNEL_FLAG_LAST) != 0)
            {
                messages.Add(_message.ToArray());
                _message.SetLength(0);
            }
        }
        return messages;
    }
}

internal sealed class BridgeSession : IDisposable
{
    private readonly IntPtr _channel;
    private readonly HashSet<int> _allowedPorts;
    private readonly ConcurrentDictionary<uint, Channel<byte[]>> _streams = new();
    private readonly object _writeLock = new();
    private readonly CancellationTokenSource _cts = new();

    public BridgeSession(IntPtr channel, HashSet<int> allowedPorts)
    {
        _channel = channel;
        _allowedPorts = allowedPorts;
    }

    // Frame types, sizes, timings and error codes only. Never requests or page content.
    private static readonly string LogPath = Path.Combine(AppContext.BaseDirectory, "bridge.log");

    internal static void Trace(string line)
    {
        try
        {
            lock (LogPath)
            {
                if (new FileInfo(LogPath) is { Exists: true, Length: > 262144 }) File.Delete(LogPath);
                File.AppendAllText(LogPath, $"{DateTime.Now:HH:mm:ss.fff} {line}\n");
            }
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    // WTSVirtualChannelRead fails with ERROR_IO_INCOMPLETE as soon as another thread writes to the
    // channel, and calling it again starts a second read into the same buffer. So read the channel's
    // file handle directly, one overlapped read at a time. Writes keep using the channel handle.
    public void Run()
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
            while (true)
            {
                Marshal.StructureToPtr(
                    new NativeOverlapped { EventHandle = done.SafeWaitHandle.DangerousGetHandle() }, overlapped, false);
                bool started = WtsApi.ReadFile(file, buffer, Size, IntPtr.Zero, overlapped) ||
                    Marshal.GetLastWin32Error() == WtsApi.ERROR_IO_PENDING;
                if (!started || !WtsApi.GetOverlappedResult(file, overlapped, out var read, true))
                {
                    var err = Marshal.GetLastWin32Error();
                    Trace($"channel read error {err}");
                    Console.WriteLine($"[bridge] channel closed (win32 err={err})");
                    break;
                }
                Marshal.Copy(buffer, chunk, 0, (int)read);
                // Small reads are stream opens and closes, which carry no page content.
                Trace($"read {read} " + Convert.ToHexString(chunk, 0, (int)Math.Min(read, read <= 64 ? 64 : 17)));
                var messages = _chunks.Read(chunk.AsSpan(0, (int)read));
                if (messages.Count > 1) Trace($"one read held {messages.Count} messages");
                foreach (var message in messages) HandleMessage(message);
            }
        }
        finally
        {
            WtsApi.CloseHandle(file);
            Marshal.FreeHGlobal(overlapped);
            Marshal.FreeHGlobal(buffer);
        }
    }

    private readonly ChunkReader _chunks = new();

    internal void HandleMessage(byte[] raw)
    {
        if (!Framing.TryDecode(raw, out var type, out var streamId, out var payload))
        {
            Trace($"undecodable message {raw.Length}");
            return;
        }
        Trace($"in {type} {streamId} {payload.Length}");
        if (raw.Length != Framing.HeaderSize + payload.Length)
            Trace($"message has {raw.Length - Framing.HeaderSize - payload.Length} extra bytes");

        switch (type)
        {
            case FrameType.Open:
                var portText = Encoding.UTF8.GetString(payload).Trim();
                if (!int.TryParse(portText, out var port) || !_allowedPorts.Contains(port))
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
        using var client = new TcpClient { NoDelay = true };
        using var stop = CancellationTokenSource.CreateLinkedTokenSource(token);
        try
        {
            stop.CancelAfter(TimeSpan.FromSeconds(3));
            await client.ConnectAsync(System.Net.IPAddress.Loopback, port, stop.Token);
            stop.CancelAfter(Timeout.Infinite);
            Trace($"connected {id} -> {port}");
            var net = client.GetStream();
            var send = WriteRequestsAsync(requests.Reader, net, stop.Token);
            var receive = ReadResponsesAsync(id, net, stop.Token);
            await Task.WhenAny(send, receive);
            stop.Cancel();
            await Task.WhenAll(send, receive);
        }
        catch (Exception ex) when (ex is IOException or SocketException or OperationCanceledException)
        {
            // A closed or unreachable service ends just this stream.
            Trace($"relay {id} ended {ex.GetType().Name}");
        }
        finally
        {
            requests.Writer.TryComplete();
            _streams.TryRemove(id, out _);
            SendFrame(FrameType.Close, id, []);
        }
    }

    private static async Task WriteRequestsAsync(ChannelReader<byte[]> reader, NetworkStream net, CancellationToken token)
    {
        await foreach (var chunk in reader.ReadAllAsync(token))
            await net.WriteAsync(chunk, token);
    }

    private async Task ReadResponsesAsync(uint id, NetworkStream net, CancellationToken token)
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
            long before = Environment.TickCount64;
            bool ok = WtsApi.WTSVirtualChannelWrite(_channel, frame, (uint)frame.Length, out var written);
            int error = ok ? 0 : Marshal.GetLastWin32Error();
            Trace($"out {type} {streamId} {payload.Length} wrote {written}/{frame.Length} in {Environment.TickCount64 - before} ms error {error}");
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

internal static class Program
{
    private const string ChannelName = "rdpview";

    public static int Main(string[] args)
    {
        if (args.Contains("--self-test"))
        {
            return RunSelfTest();
        }

        var ports = ParseAllowedPorts(args);
        Console.WriteLine($"[bridge] waiting for RDP DVC '{ChannelName}' (allowed localhost ports: {string.Join(", ", ports)})");

        while (true)
        {
            var handle = WtsApi.WTSVirtualChannelOpenEx(
                WtsApi.WTS_CURRENT_SESSION,
                ChannelName,
                WtsApi.WTS_CHANNEL_OPTION_DYNAMIC);

            if (handle == IntPtr.Zero)
            {
                Thread.Sleep(1000);
                continue;
            }

            Console.WriteLine($"[bridge] attached to DVC '{ChannelName}'");
            BridgeSession.Trace($"attached, ports {string.Join(",", ports)}");
            using var session = new BridgeSession(handle, ports);
            session.Run();
            Thread.Sleep(500);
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
        static byte[] Chunk(byte[] part, int total, uint flags)
        {
            var chunk = new byte[8 + part.Length];
            BinaryPrimitives.WriteUInt32LittleEndian(chunk, (uint)total);
            BinaryPrimitives.WriteUInt32LittleEndian(chunk.AsSpan(4), flags);
            part.CopyTo(chunk, 8);
            return chunk;
        }
        var data = Framing.Encode(FrameType.Data, 43, new byte[2000]);
        byte[] together = [.. Chunk(encoded, encoded.Length, 3), .. Chunk(data[..1600], data.Length, 1)];
        var chunks = new ChunkReader();
        var first = chunks.Read(together);
        // The end of a split message, two whole messages and a truncated header in one read.
        byte[] tail = [.. Chunk(data[1600..], data.Length, 2), .. Chunk(encoded, encoded.Length, 3),
            .. Chunk(encoded, encoded.Length, 3), 1, 2, 3];
        var second = chunks.Read(tail);
        if (first.Count != 1 || !first[0].SequenceEqual(encoded) || second.Count != 3 ||
            !second[0].SequenceEqual(data) || !second[1].SequenceEqual(encoded) || !second[2].SequenceEqual(encoded) ||
            chunks.Read([1, 2, 3]).Count != 0)
        {
            Console.Error.WriteLine("self-test failed: channel chunks");
            return 1;
        }
        // A three-chunk message whose chunks are each followed by another header in the same read.
        var large = Framing.Encode(FrameType.Data, 44, Enumerable.Range(0, 4000).Select(i => (byte)i).ToArray());
        byte[] whole = [.. Chunk(large[..1600], large.Length, 1), .. Chunk(large[1600..3200], large.Length, 0),
            .. Chunk(large[3200..], large.Length, 2), .. Chunk(encoded, encoded.Length, 3)];
        var third = chunks.Read(whole);
        if (third.Count != 2 || !third[0].SequenceEqual(large) || !third[1].SequenceEqual(encoded))
        {
            Console.Error.WriteLine("self-test failed: channel chunks");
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
