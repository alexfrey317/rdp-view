using System.Text.Json;

namespace RdpViewBridge;

// One isolated main-frame world per attached document. Keep page scripts
// and all network requests in Chrome. The phone supplies only control IDs.
internal sealed class DesktopPage(ChromeHost chrome, string session)
{
    private static readonly string Script = ReadScript();
    private static string ReadScript()
    {
        using var reader = new StreamReader(typeof(DesktopPage).Assembly.GetManifestResourceStream("desktop.js")!);
        return reader.ReadToEnd();
    }

    private int _context;
    private string? _loader, _url, _last;
    private long _nextPoll;
    public string? Document { get; private set; }
    public string? Loader => _loader;

    private Task<JsonElement> Call(string method, CancellationToken token, object? args = null) =>
        chrome.Call(method, token, args, session);

    private async Task<JsonElement> Evaluate(string url, object? action, CancellationToken token)
    {
        var expression = $"({Script}\n)({JsonSerializer.Serialize(url)},{JsonSerializer.Serialize(action)})";
        var response = await Call("Runtime.evaluate", token, new
        {
            expression, contextId = _context, returnByValue = true, userGesture = action != null,
            silent = true, timeout = 1000
        });
        return response.GetProperty("result").TryGetProperty("value", out var value) ? value : default;
    }

    public async Task<string?> Capture(string url, CancellationToken token)
    {
        if (_url == url && Environment.TickCount64 < _nextPoll) return null;
        _nextPoll = Environment.TickCount64 + 750;
        var frame = (await Call("Page.getFrameTree", token)).GetProperty("frameTree").GetProperty("frame");
        var loader = frame.GetProperty("loaderId").GetString();
        if (_loader != loader || _context == 0)
        {
            var result = await Call("Page.createIsolatedWorld", token, new
            {
                frameId = frame.GetProperty("id"), worldName = "Relay"
            });
            _context = result.GetProperty("executionContextId").GetInt32();
            _loader = loader;
            _url = null;
        }
        if (_url != url)
        {
            Document = Guid.NewGuid().ToString("N");
            _url = url;
            _last = null;
        }
        var value = await Evaluate(url, null, token);
        if (value.ValueKind == JsonValueKind.Null) return null;
        var next = value.ValueKind == JsonValueKind.String ? value.GetString() : "";
        if (next == _last) return null;
        return _last = next;
    }

    public async Task<bool> Act(string url, JsonElement message, CancellationToken token)
    {
        if (url != _url || !message.TryGetProperty("document", out var doc) || doc.GetString() != Document ||
            !message.TryGetProperty("action", out var action) || action.ValueKind != JsonValueKind.Object) return false;
        _nextPoll = 0;
        return (await Evaluate(url, action, token)).ValueKind == JsonValueKind.True;
    }
}
