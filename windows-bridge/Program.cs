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
    private readonly ConcurrentDictionary<uint, TcpClient> _streams = new();
    private readonly object _writeLock = new();
    private readonly CancellationTokenSource _cts = new();

    public BridgeSession(IntPtr channel, HashSet<int> allowedPorts)
    {
        _channel = channel;
        _allowedPorts = allowedPorts;
    }

    public void Run()
    {
        var pduBuf = new byte[65536];
        using var msgBuf = new MemoryStream();

        while (!_cts.IsCancellationRequested)
        {
            if (!WtsApi.WTSVirtualChannelRead(_channel, 1000, pduBuf, (uint)pduBuf.Length, out var read))
            {
                var err = Marshal.GetLastWin32Error();
                if (err == 995 || err == 1460) continue; // ERROR_OPERATION_ABORTED / ERROR_TIMEOUT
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

    private void HandleMessage(byte[] raw)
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
                _ = Task.Run(() => OpenStreamAsync(streamId, port));
                break;

            case FrameType.Data:
                if (_streams.TryGetValue(streamId, out var client) && client.Connected)
                {
                    try
                    {
                        client.GetStream().Write(payload);
                    }
                    catch
                    {
                        CloseStream(streamId);
                    }
                }
                break;

            case FrameType.Close:
                CloseStream(streamId);
                break;
        }
    }

    private async Task OpenStreamAsync(uint streamId, int port)
    {
        var client = new TcpClient { NoDelay = true };
        try
        {
            await client.ConnectAsync("127.0.0.1", port, _cts.Token);
            _streams[streamId] = client;
            var net = client.GetStream();
            var buf = new byte[16384];
            while (!_cts.IsCancellationRequested)
            {
                var n = await net.ReadAsync(buf, _cts.Token);
                if (n <= 0) break;
                SendFrame(FrameType.Data, streamId, buf.AsSpan(0, n));
            }
        }
        catch
        {
            // Peer closed or localhost service unreachable.
        }
        finally
        {
            CloseStream(streamId);
        }
    }

    private void CloseStream(uint streamId)
    {
        if (_streams.TryRemove(streamId, out var client))
        {
            try { client.Close(); } catch { }
            SendFrame(FrameType.Close, streamId, ReadOnlySpan<byte>.Empty);
        }
    }

    private void SendFrame(FrameType type, uint streamId, ReadOnlySpan<byte> payload)
    {
        var frame = Framing.Encode(type, streamId, payload);
        lock (_writeLock)
        {
            WtsApi.WTSVirtualChannelWrite(_channel, frame, (uint)frame.Length, out _);
        }
    }

    public void Dispose()
    {
        _cts.Cancel();
        foreach (var kv in _streams)
        {
            try { kv.Value.Close(); } catch { }
        }
        _streams.Clear();
        WtsApi.WTSVirtualChannelClose(_channel);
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
            set.Add(35826); // Deck default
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
        Console.WriteLine("windows-bridge self-test passed");
        return 0;
    }
}
