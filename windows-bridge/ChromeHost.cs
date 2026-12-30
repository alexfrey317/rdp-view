using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO.Pipes;
using System.Net.WebSockets;
using System.Text.Json;

namespace RdpViewBridge;

// Chrome asks for approval per browser connection. Keep that connection on the
// desktop, but create a fresh pipe and tab session for each visit from the phone.
internal sealed class ChromeHost
{
    internal static readonly string PipeName = $"RDPView.Relay.{Process.GetCurrentProcess().SessionId}";
    private readonly ClientWebSocket _socket = new();
    private readonly ConcurrentDictionary<int, TaskCompletionSource<JsonElement>> _requests = new();
    private int _next;
    internal event Action<JsonElement>? Event;

    internal static async Task<int> Run()
    {
        var host = new ChromeHost();
        using var socket = host._socket;
        using var stop = new CancellationTokenSource();
        try
        {
            var file = Path.Combine(Environment.GetEnvironmentVariable("LOCALAPPDATA")!,
                "Google", "Chrome", "User Data", "DevToolsActivePort");
            var lines = File.ReadAllLines(file);
            if (lines.Length != 2 || !ushort.TryParse(lines[0], out var port) || port == 0 ||
                !lines[1].StartsWith("/devtools/browser", StringComparison.Ordinal))
                throw new InvalidDataException();

            socket.Options.Proxy = null;
            Console.WriteLine("Approve the connection in Chrome.");
            await socket.ConnectAsync(new Uri($"ws://127.0.0.1:{port}{lines[1]}"), stop.Token);
            var receive = host.Receive(stop);
            var contexts = await host.Call("Target.getBrowserContexts", stop.Token);
            var profile = contexts.GetProperty("defaultBrowserContextId").GetString()!;
            if (string.IsNullOrEmpty(profile)) throw new InvalidDataException();
            while (!stop.IsCancellationRequested)
            {
                using var pipe = new NamedPipeServerStream(PipeName, PipeDirection.InOut, 1,
                    PipeTransmissionMode.Byte, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
                Console.WriteLine($"Ready: {PipeName}");
                await pipe.WaitForConnectionAsync(stop.Token);
                await new RelaySession(host, profile, pipe).Run(stop.Token);
            }
            await receive;
        }
        catch (Exception ex) when (ex is IOException or WebSocketException or InvalidDataException
            or UnauthorizedAccessException or OperationCanceledException or KeyNotFoundException or ChromeError
            or TimeoutException or JsonException)
        {
            var message = $"Relay stopped ({ex.GetType().Name}). Check chrome://inspect/#remote-debugging in Windows Chrome.";
            BridgeSession.Trace(message);
            Console.Error.WriteLine(message);
        }
        return 1;
    }

    internal sealed class ChromeError(string method) : Exception(method);

    internal async Task<JsonElement> Call(string method, CancellationToken token, object? args = null, string? sessionId = null)
    {
        // Commands originate on the single phone event loop, never on the socket reader.
        int id = ++_next;
        var reply = new TaskCompletionSource<JsonElement>(TaskCreationOptions.RunContinuationsAsynchronously);
        _requests[id] = reply;
        try
        {
            var body = sessionId == null
                ? JsonSerializer.SerializeToUtf8Bytes(new { id, method, @params = args ?? new { } })
                : JsonSerializer.SerializeToUtf8Bytes(new { id, method, @params = args ?? new { }, sessionId });
            // A phone disconnect must not abort the shared browser socket mid-send.
            token.ThrowIfCancellationRequested();
            await _socket.SendAsync(body, WebSocketMessageType.Text, true, CancellationToken.None);
            var message = await reply.Task.WaitAsync(TimeSpan.FromSeconds(8), token);
            if (!message.TryGetProperty("result", out var result)) throw new ChromeError(method);
            return result;
        }
        finally { _requests.TryRemove(id, out _); }
    }

    private async Task Receive(CancellationTokenSource stop)
    {
        try
        {
            using var buffer = new MemoryStream();
            var chunk = new byte[65536];
            while (true)
            {
                var part = await _socket.ReceiveAsync(chunk, stop.Token);
                if (part.MessageType == WebSocketMessageType.Close) return;
                buffer.Write(chunk, 0, part.Count);
                if (buffer.Length > 16_777_216) throw new InvalidDataException();
                if (!part.EndOfMessage) continue;
                var message = JsonSerializer.Deserialize<JsonElement>(buffer.GetBuffer().AsSpan(0, (int)buffer.Length));
                buffer.SetLength(0);
                if (!message.TryGetProperty("id", out var id)) Event?.Invoke(message);
                else if (_requests.TryGetValue(id.GetInt32(), out var reply)) reply.TrySetResult(message);
            }
        }
        finally { stop.Cancel(); }
    }
}
