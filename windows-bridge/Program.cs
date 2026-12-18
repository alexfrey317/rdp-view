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

    [DllImport("wtsapi32.dll", SetLastError = true)]
    public static extern bool WTSVirtualChannelRead(
        IntPtr channelHandle,
        uint timeOut,
        byte[] buffer,
        uint bufferSize,
        out uint bytesRead);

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

    public BridgeSession(IntPtr channel, HashSet<int> allowedPorts)
    {
        _channel = channel;
        _allowedPorts = allowedPorts;
    }

    // ERROR_IO_INCOMPLETE (996) is a pending read.
    internal static bool RetryRead(int error) => error is 995 or 996 or 1460;

    public void Run()
    {
        var pduBuf = new byte[65536];
        using var msgBuf = new MemoryStream();

        while (!_cts.IsCancellationRequested)
        {
            if (!WtsApi.WTSVirtualChannelRead(_channel, 1000, pduBuf, (uint)pduBuf.Length, out var read))
            {
                var err = Marshal.GetLastWin32Error();
                if (RetryRead(err)) continue;
                Console.WriteLine($"[bridge] channel closed (win32 err={err})");
                break;
            }
            if (read == 0) continue;
            if (read < WtsApi.CHANNEL_PDU_HEADER_SIZE) continue;

            var flags = BinaryPrimitives.ReadUInt32LittleEndian(pduBuf.AsSpan(4, 4));
            if ((flags & WtsApi.CHANNEL_FLAG_FIRST) != 0)
            {
                msgBuf.SetLength(0);
            }
            msgBuf.Write(pduBuf, WtsApi.CHANNEL_PDU_HEADER_SIZE, (int)read - WtsApi.CHANNEL_PDU_HEADER_SIZE);

            if ((flags & WtsApi.CHANNEL_FLAG_LAST) != 0)
            {
                HandleMessage(msgBuf.ToArray());
                msgBuf.SetLength(0);
            }
        }
    }

    internal void HandleMessage(byte[] raw)
    {
        if (!Framing.TryDecode(raw, out var type, out var streamId, out var payload))
        {
            return;
        }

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
            WtsApi.WTSVirtualChannelWrite(_channel, frame, (uint)frame.Length, out _);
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
        // A pending read is retried. A disconnected pipe is terminal.
        if (!BridgeSession.RetryRead(996) || BridgeSession.RetryRead(233)) return 1;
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
