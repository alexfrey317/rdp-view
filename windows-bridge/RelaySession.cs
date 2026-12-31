using System.Buffers.Binary;
using System.Text.Json;
using System.Threading.Channels;
using System.Web;

namespace RdpViewBridge;

internal sealed class RelaySession(ChromeHost chrome, string profile, Stream phone)
{
    private sealed record Tab(int id, string target, string title, string url, bool active, int index, string? group);
    // A drag can arrive faster than Chrome acknowledges input. Keep its place
    // in the queue but update the coordinates until the consumer takes it.
    private sealed class Move(int id, JsonElement message)
    {
        public readonly int Id = id;
        private object? _latest = message;
        public bool Replace(JsonElement next) => Interlocked.Exchange(ref _latest, next) != null;
        public JsonElement Take() => (JsonElement)Interlocked.Exchange(ref _latest, null)!;
    }
    private Tab[] _tabs = [];
    private Tab? _selected;
    private int _nextId, _width, _height, _sequence;
    private string? _tabSession, _page, _pending, _lastSent, _createdPage;
    private readonly HashSet<int> _inFlight = [];
    private bool _largeFrame;
    private readonly Channel<object> _output = Channel.CreateBounded<object>(32);
    private bool _loading;
    private bool _local;
    private bool _desktop;
    private DesktopPage? _document;
    private int _revision, _selection;
    private long _firstFrame, _attachingUntil, _restoreAt, _dragUntil;
    private CancellationToken _browserLifetime;
    private (double X, double Y) _scroll;
    private const int MaxEdge = 2700;
    private const int MotionEdge = 540;
    private const int SettleMs = 350;
    private static readonly object Motion = new { format = "jpeg", quality = 40, maxWidth = MotionEdge, maxHeight = MotionEdge };
    private static readonly object Picture = new { format = "jpeg", quality = 76 };
    private static readonly object FullSize = new { format = "jpeg", quality = 76, maxWidth = MaxEdge, maxHeight = MaxEdge };

    private static string? Field(JsonElement e, string name) =>
        e.TryGetProperty(name, out var v) ? v.GetString() : null;

    internal async Task Run(CancellationToken token)
    {
        _browserLifetime = token;
        using var stop = CancellationTokenSource.CreateLinkedTokenSource(token);
        var queue = Channel.CreateBounded<object>(128);
        void Post(JsonElement m)
        {
            if (!queue.Writer.TryWrite(m)) stop.Cancel();
        }
        chrome.Event += Post;
        using var timer = new Timer(_ => Post(default), null, 250, 250);
        var input = ReadPhone(queue.Writer, stop);
        var output = WritePhone(stop);
        try
        {
            await foreach (var item in queue.Reader.ReadAllAsync(stop.Token))
            {
                stop.Token.ThrowIfCancellationRequested();
                var message = item is Move move ? move.Take() : (JsonElement)item;
                try
                {
                    if (message.ValueKind == JsonValueKind.Undefined)
                    {
                        if (!_local && _width == 0) continue;
                        await Refresh(stop.Token);
                        if (_desktop) await PublishPage(stop.Token);
                        if (_local) continue;
                        if (_page != null && _restoreAt != 0 && Environment.TickCount64 >= _restoreAt)
                            await ChangeQuality(false, stop.Token);
                        if (_page != null && _firstFrame != 0 && Environment.TickCount64 >= _firstFrame)
                        {
                            _firstFrame = 0;
                            _pending = Field(await Page("Page.captureScreenshot", stop.Token, Picture), "data");
                            await Flush(stop.Token);
                        }
                    }
                    else if (message.TryGetProperty("method", out _)) await Event(message, stop.Token);
                    else await Command(message, stop.Token);
                }
                catch (ChromeHost.ChromeError ex)
                {
                    _createdPage = null;
                    BridgeSession.Trace($"Relay failed: {ex.Message}");
                    await Send(new { type = "error", selection = _selection, message = "Chrome could not complete that action. Choose a regular web tab." }, stop.Token);
                }
            }
        }
        catch (Exception ex) when (ex is IOException or OperationCanceledException or TimeoutException
            or JsonException or KeyNotFoundException or InvalidOperationException or FormatException or InvalidDataException) { }
        finally
        {
            chrome.Event -= Post;
            stop.Cancel();
            try { if (!token.IsCancellationRequested) await Detach(); }
            finally { await Task.WhenAll(input, output); }
        }
    }

    private async Task ReadPhone(ChannelWriter<object> queue, CancellationTokenSource stop)
    {
        var header = new byte[4];
        Move? move = null;
        try
        {
            while (true)
            {
                await phone.ReadExactlyAsync(header, stop.Token);
                var length = BinaryPrimitives.ReadInt32LittleEndian(header);
                if (length is < 1 or > 1_048_576) break;
                var body = new byte[length];
                await phone.ReadExactlyAsync(body, stop.Token);
                var m = JsonSerializer.Deserialize<JsonElement>(body);
                if (!m.TryGetProperty("type", out _) || m.TryGetProperty("method", out _)) break;
                var type = Field(m, "type");
                if (type == "touchMove" && m.TryGetProperty("id", out var target))
                {
                    var id = target.GetInt32();
                    if (move?.Id == id && move.Replace(m)) continue;
                    move = new Move(id, m);
                    await queue.WriteAsync(move, stop.Token);
                }
                else
                {
                    if (type != "ack") move = null;
                    await queue.WriteAsync(m, stop.Token);
                }
            }
        }
        catch (Exception ex) when (ex is IOException or OperationCanceledException or JsonException or InvalidOperationException or FormatException) { }
        finally { stop.Cancel(); }
    }

    // Keep touch dispatch independent of frame serialization and slow RDP writes.
    private Task Send(object message, CancellationToken token) => _output.Writer.WriteAsync(message, token).AsTask();

    private async Task WritePhone(CancellationTokenSource stop)
    {
        try
        {
            await foreach (var message in _output.Reader.ReadAllAsync(stop.Token))
            {
                var body = JsonSerializer.SerializeToUtf8Bytes(message);
                await phone.WriteAsync(BitConverter.GetBytes(body.Length), stop.Token);
                await phone.WriteAsync(body, stop.Token);
            }
        }
        catch (Exception ex) when (ex is IOException or OperationCanceledException) { }
        finally { stop.Cancel(); }
    }

    private Task<JsonElement> Page(string method, CancellationToken token, object? args = null) =>
        chrome.Call(method, token, args, _page ?? throw new ChromeHost.ChromeError(method));

    private async Task Detach()
    {
        var sessionId = _tabSession;
        var page = _page;
        _tabSession = _page = _pending = _lastSent = null;
        _document = null;
        _firstFrame = _restoreAt = _dragUntil = 0;
        _loading = false;
        if (sessionId == null) return;
        // The phone can disappear halfway through a tab switch. Keep cleanup
        // tied to the browser connection and restore the old page explicitly.
        async Task Release(string method, object? args = null, string? target = null)
        {
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(_browserLifetime);
            deadline.CancelAfter(1000);
            try { await chrome.Call(method, deadline.Token, args, target); }
            catch (ChromeHost.ChromeError) { } // Page or tab already gone.
            catch (OperationCanceledException) when (!_browserLifetime.IsCancellationRequested) { }
            catch (TimeoutException) { }
        }
        if (!_local && page != null)
        {
            await Release("Emulation.clearDeviceMetricsOverride", target: page);
            await Release("Emulation.setTouchEmulationEnabled", new { enabled = false }, page);
            await Release("Page.stopScreencast", target: page);
        }
        await Release("Target.detachFromTarget", new { sessionId });
    }

    // Installed app windows also report an active tab at index zero.
    // Exclude the workspace origins before selecting or attaching to any tab.
    private static bool WorkspaceApp(string? url) =>
        Uri.TryCreate(url, UriKind.Absolute, out var uri) && uri.Port is 3190 or 3191 or 3200 &&
        (uri.IsLoopback || uri.IdnHost.TrimEnd('.').Equals("localhost", StringComparison.OrdinalIgnoreCase));

    private static bool Shareable(string? url)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) ||
            uri.Scheme is not ("http" or "https") || uri.Host == "" || uri.UserInfo != "") return false;
        // Keep common sign-in callbacks out of the tab list and navigation commands.
        return !HasPrivateFields(uri.Query + uri.Fragment);
    }

    private static bool HasPrivateFields(string text)
    {
        var fields = HttpUtility.ParseQueryString(text.Replace('?', '&').Replace('#', '&'));
        return fields.AllKeys.Any(key => key?.ToLowerInvariant() is
            "code" or "access_token" or "id_token" or "refresh_token" or "token" or "samlresponse" or "password");
    }

    private Task Snapshot(CancellationToken token) => Send(new
    {
        type = "tabs", id = _selected?.id, revision = _revision, selection = _selection, desktop = _desktop,
        tabs = _tabs.Select(t => new
        {
            t.id, key = _local ? t.target : null, t.title, t.url, t.group,
            loading = _loading && t == _selected
        }).ToArray()
    }, token);

    private async Task PublishPage(CancellationToken token)
    {
        if (_page == null || _selected == null || !Shareable(_selected.url)) return;
        _document ??= new DesktopPage(chrome, _page);
        try
        {
            var content = await _document.Capture(_selected.url, token);
            if (content != null) await Send(new
            {
                type = "content", _selected.id, _selected.url, selection = _selection,
                document = _document.Document, loader = _document.Loader, content
            }, token);
        }
        catch (ChromeHost.ChromeError)
        {
            // The execution context can disappear between a redirect and the next poll.
            _document = null;
        }
    }

    // Only tab targets carry the actual strip position and active flag. Chrome
    // doesn't emit a target event for every selection or reorder.
    private async Task Refresh(CancellationToken token, int? preferred = null)
    {
        var result = await chrome.Call("Target.getTargets", token, new { filter = new[] { new { type = "tab" } } });
        var tabs = new List<Tab>();
        foreach (var item in result.GetProperty("targetInfos").EnumerateArray())
        {
            if (Field(item, "browserContextId") != profile || !item.TryGetProperty("embedderData", out var meta)) continue;
            var url = Field(item, "url") ?? "";
            if (WorkspaceApp(url)) continue;
            if (!url.StartsWith("https://") && !url.StartsWith("http://"))
            {
                if (url is not ("about:blank" or "chrome://newtab/" or "chrome://new-tab-page/")) continue;
                url = "";
            }
            var title = Field(item, "title") ?? "";
            // A login redirect can replace the URL while retaining its old title.
            if (_local && (title.Contains("://") || (title.Contains('=') && HasPrivateFields(title)))) title = "";
            if (_local && url != "" && !Shareable(url))
            {
                // On untitled pages Chrome uses the URL itself as the title.
                title = "Private address";
                url = "about:private";
            }
            var target = Field(item, "targetId")!;
            var id = _tabs.FirstOrDefault(t => t.target == target)?.id ?? ++_nextId;
            tabs.Add(new(id, target, title, url,
                meta.GetProperty("tabActive").GetBoolean(), meta.GetProperty("tabStripIndex").GetInt32(),
                Field(meta, "tabGroupId")));
        }
        var next = tabs.OrderBy(t => t.index).ThenBy(t => t.id).ToArray();
        var current = next.FirstOrDefault(t => t.active && _createdPage != null && t.url == "" && !_tabs.Any(old => old.id == t.id))
            ?? next.FirstOrDefault(t => t.active && t.id == preferred)
            ?? next.FirstOrDefault(t => t.active && _tabs.Any(old => old.id == t.id && !old.active))
            ?? next.FirstOrDefault(t => t.active && t.id == _selected?.id)
            ?? next.FirstOrDefault(t => t.active);
        var change = current?.id != _selected?.id;
        var updated = change || !_tabs.SequenceEqual(next);
        if (change) await Detach();
        // A newly opened tab may finish painting while Chrome still reports
        // about:blank. Request a fresh frame if no paint follows the URL update.
        else if (!_local && _selected?.url == "" && current?.url.Length > 0)
            _firstFrame = Environment.TickCount64 + 120;
        if (_selected?.url != current?.url) _document = null;
        _tabs = next;
        _selected = current;
        if ((updated || (_local && preferred != null)) && _page != null) await Snapshot(token);
        if (current == null)
        {
            if (updated || preferred != null)
            {
                await Snapshot(token);
                await Send(new { type = "error", selection = _selection, message = "Select a web tab or tap + to open one." }, token);
            }
            return;
        }
        if (_tabSession != null)
        {
            if (_page != null || Environment.TickCount64 < _attachingUntil) return;
            await Detach();
            throw new ChromeHost.ChromeError("page attachment");
        }
        _attachingUntil = Environment.TickCount64 + 3000;
        var attached = await chrome.Call("Target.attachToTarget", token, new { targetId = current.target, flatten = true });
        _tabSession = Field(attached, "sessionId");
        await chrome.Call("Target.setAutoAttach", token,
            new { autoAttach = true, waitForDebuggerOnStart = false, flatten = true }, _tabSession);
    }

    // The phone sends points. Chrome's screencast uses the visible surface,
    // so changing deviceScaleFactor alone still sends one pixel per point.
    private int Scale => Math.Min(3, MaxEdge / Math.Max(_width, _height));

    // Downsample in Chrome while the page is changing. Keep layout and input scale
    // fixed and request a fresh full-resolution frame even on a static page.
    private async Task ChangeQuality(bool moving, CancellationToken token)
    {
        await Page("Page.stopScreencast", token);
        await Page("Page.startScreencast", token, moving ? Motion : FullSize);
        _pending = null;
        _firstFrame = moving ? 0 : Environment.TickCount64 + 120;
        _restoreAt = moving ? Environment.TickCount64 + SettleMs : 0;
    }

    private async Task Resize(CancellationToken token)
    {
        var scale = Scale;
        await Page("Emulation.setDeviceMetricsOverride", token, new
        {
            width = _width, height = _height, mobile = true,
            deviceScaleFactor = scale, scale, dontSetVisibleSize = true
        });
        await Page("Emulation.setVisibleSize", token, new { width = _width * scale, height = _height * scale });
        _pending = _lastSent = null;
        _firstFrame = Environment.TickCount64 + 120;
    }

    // Chrome can label a frame from the previous layout with the new viewport
    // metadata. A late encode can arrive even after the new surface is ready.
    private bool PreviousLayout(string data)
    {
        Span<byte> header = stackalloc byte[384];
        if (data.Length < 512 || !Convert.TryFromBase64Chars(data.AsSpan(0, 512), header, out _)) return false;
        var start = header.IndexOf((ReadOnlySpan<byte>)[0xff, 0xc0]);
        if (start < 0 || start + 9 > header.Length) return false;
        var height = BinaryPrimitives.ReadUInt16BigEndian(header[(start + 5)..]);
        var width = BinaryPrimitives.ReadUInt16BigEndian(header[(start + 7)..]);
        return Math.Abs(width * _height - height * _width) > 2 * (_width + _height)
            || (_restoreAt != 0 ? Math.Max(width, height) > MotionEdge + 2
                : width + 2 < _width * Scale || height + 2 < _height * Scale);
    }

    private async Task Event(JsonElement m, CancellationToken token)
    {
        string? session = Field(m, "sessionId");
        var args = m.GetProperty("params");
        var method = Field(m, "method");
        if (method == "Target.detachedFromTarget" && _tabSession != null &&
            (Field(args, "sessionId") == _tabSession || (_page != null && Field(args, "sessionId") == _page)))
        {
            // Chrome can replace a page without replacing the tab (e.g. prerender).
            // Reattach to discover the new foreground page, ignoring old events.
            await Detach();
            await Refresh(token);
            return;
        }
        if (_tabSession != null && session == _tabSession && method == "Target.attachedToTarget")
        {
            var info = args.GetProperty("targetInfo");
            if (Field(info, "type") != "page" || Field(info, "subtype") != null) return;
            _page = Field(args, "sessionId");
            _document = null;
            _pending = null;
            if (!_local)
            {
                await Page("Page.enable", token);
                await Page("Emulation.setTouchEmulationEnabled", token, new { enabled = true });
                await Resize(token);
                _restoreAt = 0;
                await Page("Page.startScreencast", token, FullSize);
            }
            // The phone can send "go" immediately after either message.
            await Snapshot(token);
            if (_desktop) await PublishPage(token);
            if (_createdPage != null)
            {
                var created = _createdPage;
                _createdPage = null;
                if (Field(info, "targetId") != created) throw new ChromeHost.ChromeError("new");
                await Send(new { type = "created", id = _selected!.id }, token);
            }
            return;
        }
        if (_local || _page == null || session != _page) return;
        switch (method)
        {
            case "Page.screencastFrame":
                await Page("Page.screencastFrameAck", token, new { sessionId = args.GetProperty("sessionId") });
                var data = Field(args, "data")!;
                if (PreviousLayout(data)) break;
                _firstFrame = 0;
                // A drag against a scroll boundary may never repaint. Keep
                // the sharp image until Chrome produces an actual update.
                if (_restoreAt == 0 && Environment.TickCount64 < _dragUntil)
                {
                    if (data == _lastSent) break;
                    await ChangeQuality(true, token);
                    break;
                }
                // Chrome only reports the root scroll offset. Briefly count
                // repaints after a drag as momentum in an inner scroll panel.
                // Cap that extension so animations can't keep text blurry.
                if (_restoreAt != 0 && args.TryGetProperty("metadata", out var meta))
                {
                    var offset = (meta.GetProperty("scrollOffsetX").GetDouble(), meta.GetProperty("scrollOffsetY").GetDouble());
                    var now = Environment.TickCount64;
                    if (offset != _scroll || now < _dragUntil + 400)
                        _restoreAt = now + SettleMs;
                    _scroll = offset;
                }
                _pending = data;
                await Flush(token);
                break;
            case "Page.frameNavigated":
                if (args.GetProperty("frame").TryGetProperty("parentId", out _)) break;
                if (_restoreAt == 0) await ChangeQuality(true, token);
                await Refresh(token);
                break;
            case "Page.frameStartedLoading":
            case "Page.frameStoppedLoading":
                bool loading = method == "Page.frameStartedLoading";
                if (_loading == loading) break;
                _loading = loading;
                await Snapshot(token);
                break;
        }
    }

    // The phone acknowledges frames after decoding. Replace older unsent frames.
    private async Task Flush(CancellationToken token)
    {
        if (_pending == null || _selected?.url.Length is not > 0) return;
        // Pipeline small previews. While a large image is in transit keep
        // replacing the next frame here, where it can still be dropped.
        bool large = _pending.Length > 80_000;
        if (_inFlight.Count >= 2 || (_inFlight.Count != 0 && (_largeFrame || large))) return;
        _largeFrame = large;
        _inFlight.Add(++_sequence);
        await Send(new { type = "frame", id = _selected.id, seq = _sequence, data = _pending }, token);
        _lastSent = _restoreAt == 0 ? _pending : null;
        _pending = null;
    }

    private async Task Command(JsonElement m, CancellationToken token)
    {
        var type = Field(m, "type");
        // The first request chooses the protocol for this pipe. A local
        // client never enters the viewport, input or screencast paths.
        if (type == "local" && _width == 0 && !_local)
        {
            _local = true;
            _desktop = m.TryGetProperty("desktop", out var desktop) && desktop.ValueKind == JsonValueKind.True;
            await Refresh(token, -1);
            return;
        }
        if (_local && type is not ("select" or "new" or "close" or "navigate") &&
            !(_desktop && type is "action" or "back" or "forward" or "reload")) return;
        if (type == "size")
        {
            _width = Math.Clamp(m.GetProperty("width").GetInt32(), 1, 2048);
            _height = Math.Clamp(m.GetProperty("height").GetInt32(), 1, 2048);
            if (_page != null) await Resize(token);
            await Refresh(token, _selected?.id ?? -1);
            return;
        }
        if (!_local && _width == 0) return;
        if (type == "ack")
        {
            if (_inFlight.Remove(m.GetProperty("seq").GetInt32())) await Flush(token);
            return;
        }
        if (type == "new")
        {
            var created = await chrome.Call("Target.createTarget", token, new { url = "about:blank" });
            _createdPage = Field(created, "targetId");
            await Refresh(token);
            if (_selected?.url != "" || _page != null) throw new ChromeHost.ChromeError("new");
            return;
        }
        if (!m.TryGetProperty("id", out var key)) return;
        // A normal tab can have become an app since the last poll. Refresh
        // before resolving the command, without acknowledging a select early.
        try
        {
            if (_local || type is "select" or "close") await Refresh(token);
        }
        finally
        {
            // A poll preceding the command belongs to the previous revision.
            // Errors, including a failed poll, must settle the new request.
            if (_local && type == "select" && m.TryGetProperty("selection", out var selection))
            {
                _selection = selection.GetInt32();
                // The phone may have skipped this page while waiting for an
                // earlier swipe. Send a fresh control map even on reselect.
                _document = null;
            }
            if (_local && type == "navigate" && m.TryGetProperty("revision", out var revision))
                _revision = revision.GetInt32();
        }
        var tab = _tabs.FirstOrDefault(t => t.id == key.GetInt32());
        if (tab == null)
        {
            if (_local && type == "select") await Refresh(token, key.GetInt32());
            return;
        }
        if (type is "select" or "close")
        {
            await chrome.Call(type == "select" ? "Target.activateTarget" : "Target.closeTarget", token,
                new { targetId = tab.target });
            await Refresh(token, tab.id);
            return;
        }
        if (tab != _selected) return;
        if (_page == null) throw new ChromeHost.ChromeError("waiting for page");
        switch (type)
        {
            case "action" when _desktop:
                if (_document == null || !Shareable(tab.url) || !await _document.Act(tab.url, m, token))
                    await Send(new { type = "rejected", tab.id, selection = _selection }, token);
                else if (!m.GetProperty("action").TryGetProperty("text", out _)) await PublishPage(token);
                break;
            case "navigate" when _local:
                var destination = Field(m, "url");
                if (!Shareable(destination) || WorkspaceApp(destination)) return;
                if (m.TryGetProperty("history", out var traversal) && traversal.GetBoolean())
                {
                    // WebKit and Chrome histories can diverge during sign-in.
                    // Only traverse Chrome's history when the destination agrees.
                    var state = await Page("Page.getNavigationHistory", token);
                    var list = state.GetProperty("entries");
                    int position = state.GetProperty("currentIndex").GetInt32();
                    int direction = m.TryGetProperty("direction", out var step) ? step.GetInt32() : 0;
                    foreach (int next in new[] { position - 1, position + 1 })
                    {
                        if (direction != 0 && next - position != direction) continue;
                        if (next < 0 || next >= list.GetArrayLength() || Field(list[next], "url") != destination) continue;
                        await Page("Page.navigateToHistoryEntry", token, new { entryId = list[next].GetProperty("id") });
                        return;
                    }
                }
                await Page("Page.navigate", token, new { url = destination });
                break;
            case "go":
                var text = Field(m, "text")?.Trim() ?? "";
                if (text.Length == 0) return;
                if (!text.Contains("://") && !text.Any(char.IsWhiteSpace) &&
                    (text.Split('/')[0].Contains('.') || text.StartsWith("localhost:") || text.StartsWith("localhost/")))
                    text = "https://" + text;
                var url = Uri.TryCreate(text, UriKind.Absolute, out var uri) && uri.Scheme is "http" or "https"
                    ? uri.AbsoluteUri : "https://www.google.com/search?q=" + Uri.EscapeDataString(text);
                await Page("Page.navigate", token, new { url });
                break;
            case "reload": await Page("Page.reload", token); break;
            case "back": case "forward":
                var history = await Page("Page.getNavigationHistory", token);
                int index = history.GetProperty("currentIndex").GetInt32() + (type == "back" ? -1 : 1);
                var entries = history.GetProperty("entries");
                if (index >= 0 && index < entries.GetArrayLength())
                    await Page("Page.navigateToHistoryEntry", token, new { entryId = entries[index].GetProperty("id") });
                break;
            case "touchStart": case "touchMove": case "touchEnd": case "touchCancel":
                if (type == "touchMove")
                {
                    _dragUntil = Environment.TickCount64 + 200;
                    if (_restoreAt != 0) _restoreAt = Environment.TickCount64 + SettleMs;
                }
                var touchPoints = m.GetProperty("points").EnumerateArray().Select(p => new
                {
                    x = p.GetProperty("x").GetDouble() * Scale,
                    y = p.GetProperty("y").GetDouble() * Scale
                });
                await Page("Input.dispatchTouchEvent", token, new { type, touchPoints });
                if (type == "touchEnd")
                {
                    const string expression = """
                        (() => {
                            let el = document.activeElement;
                            while (el?.contentDocument?.activeElement) el = el.contentDocument.activeElement;
                            return !!(el?.matches("input:not([type=button]):not([type=submit]),textarea,iframe,frame") || el?.isContentEditable);
                        })()
                        """;
                    var r = await Page("Runtime.evaluate", token, new { expression });
                    var visible = r.GetProperty("result").TryGetProperty("value", out var v) && v.ValueKind == JsonValueKind.True;
                    await Send(new { type = "keyboard", tab.id, visible }, token);
                }
                break;
            case "text": await Page("Input.insertText", token, new { text = Field(m, "text") }); break;
            case "enter": case "delete":
                var keyName = type == "enter" ? "Enter" : "Backspace";
                var code = type == "enter" ? 13 : 8;
                await Page("Input.dispatchKeyEvent", token,
                    new { type = "keyDown", key = keyName, windowsVirtualKeyCode = code, text = code == 13 ? "\r" : "" });
                await Page("Input.dispatchKeyEvent", token, new { type = "keyUp", key = keyName, windowsVirtualKeyCode = code });
                break;
        }
    }
}
