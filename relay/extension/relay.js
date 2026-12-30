// The debugger is attached only while the phone is displaying a regular web tab.
let port, size, target, active, lastTabs, pending, refreshTimer;
// Cancel applies to the Chrome session, including automatic phone reconnects.
let canceled = false;
const stopped = {type: 'error', message: 'Sharing stopped. Click RDPView Relay in Chrome to resume.'};
let closing = false;
let serial = Promise.resolve();
const inFlight = new Set();
let sequence = 0;

function send(message) {
    port?.postMessage(message);
}

function run(action) {
    serial = serial.then(action).catch(() => {
        send({type: 'error', message: 'Chrome could not complete that action.'});
    });
}

function connect() {
    if (port || closing) return;
    port = chrome.runtime.connectNative('com.rdpview.relay');
    port.onMessage.addListener(message => {
        if (message.type === 'ack') {
            if (inFlight.delete(message.seq)) flush();
        } else {
            run(() => command(message));
        }
    });
    port.onDisconnect.addListener(() => {
        const failed = chrome.runtime.lastError;
        const retry = !!size || canceled || !failed;
        closing = true;
        port = undefined;
        run(async () => {
            // Finish accepted edits before clearing state, including any outstanding refresh.
            await detach();
            size = active = lastTabs = undefined;
            closing = false;
            inFlight.clear();
            if (retry) setTimeout(connect, 200);
        });
    });
}
chrome.runtime.onStartup.addListener(connect);
chrome.runtime.onInstalled.addListener(connect);
chrome.action.onClicked.addListener(() => {
    canceled = false;
    connect();
    run(refresh);
});

async function detach() {
    const old = target;
    target = pending = undefined;
    if (old) await chrome.debugger.detach(old).catch(() => {});
}

function scheduleRefresh() {
    if (canceled || !size || refreshTimer) return;
    refreshTimer = setTimeout(() => {
        refreshTimer = undefined;
        run(refresh);
    }, 25);
}
for (const event of [chrome.tabs.onActivated, chrome.tabs.onCreated, chrome.tabs.onRemoved,
    chrome.tabs.onMoved, chrome.tabs.onAttached, chrome.tabs.onReplaced, chrome.windows.onFocusChanged]) {
    event.addListener(scheduleRefresh);
}
chrome.tabs.onUpdated.addListener((_, change) => {
    if (change.url || change.status || change.title) scheduleRefresh();
});

async function refresh() {
    if (canceled || !size || !port) return;
    const [all, focused] = await Promise.all([
        chrome.tabs.query({windowType: 'normal'}),
        chrome.windows.getLastFocused({windowTypes: ['normal']})
    ]);
    if (canceled || !size || !port) return;
    const tabs = all.filter(t => !t.incognito);
    const current = tabs.find(t => t.windowId === focused.id && t.active);
    const id = current?.id;
    const state = {type: 'tabs', id, tabs: tabs.map(({id, title, url, status}) =>
        ({id, title: title || "", url: /^https?:/.test(url) ? url : '', loading: status === 'loading'}))};
    const snapshot = JSON.stringify(state);
    if (snapshot !== lastTabs) send(state);
    lastTabs = snapshot;
    active = id;
    if (!/^https?:/.test(current?.url)) {
        await detach();
        if (!current) send({type: 'error', message: 'Choose a regular Chrome window.'});
        return;
    }
    if (target?.tabId === id) return;
    await detach();
    const tab = {tabId: id};
    try {
        await chrome.debugger.attach(tab, '1.3');
        target = tab;
        await chrome.debugger.sendCommand(tab, 'Emulation.setTouchEmulationEnabled', {enabled: true});
        await resize();
        const before = sequence;
        const settings = {format: 'jpeg', quality: 80};
        await chrome.debugger.sendCommand(tab, 'Page.startScreencast', settings);
        // A static tab can stay silent until the next repaint.
        setTimeout(async () => {
            if (target !== tab || sequence !== before || pending) return;
            const shot = await chrome.debugger.sendCommand(tab, 'Page.captureScreenshot', settings).catch(() => null);
            if (target !== tab || sequence !== before || pending) return;
            if (!shot) return send({type: 'error', message: 'Chrome could not display this tab.'});
            pending = shot.data;
            flush();
        }, 120);
    } catch {
        await detach();
        send({type: 'error', message: 'Chrome cannot share this tab. Check DevTools and browser policy.'});
    }
}

async function resize() {
    await chrome.debugger.sendCommand(target, 'Emulation.setDeviceMetricsOverride',
        {...size, mobile: true, deviceScaleFactor: 2});
}

// Never queue a movie behind a slow connection. Keep only the latest unsent frame.
function flush() {
    if (!pending || inFlight.size >= 2 || !port) return;
    inFlight.add(++sequence);
    send({type: 'frame', id: target.tabId, seq: sequence, data: pending});
    pending = undefined;
}
chrome.debugger.onEvent.addListener((source, method, event) => {
    if (source.tabId !== target?.tabId || method !== 'Page.screencastFrame') return;
    chrome.debugger.sendCommand(target, 'Page.screencastFrameAck', {sessionId: event.sessionId}).catch(() => {});
    pending = event.data;
    flush();
});
chrome.debugger.onDetach.addListener((source, reason) => {
    if (source.tabId !== target?.tabId) return;
    target = pending = undefined;
    if (reason === 'canceled_by_user') {
        canceled = true;
        lastTabs = undefined;
        send(stopped);
    }
});

async function command(m) {
    if (m.type === 'size') size = {width: m.width, height: m.height};
    if (canceled) return send(stopped);
    if (m.type === 'size') {
        if (target) await resize();
        return refresh();
    }
    if (!size) return;
    if (m.type === 'select' || m.type === 'close') {
        const tab = await chrome.tabs.get(m.id);
        if (tab.incognito) return;
        if (m.type === 'close') return chrome.tabs.remove(m.id);
        await chrome.tabs.update(m.id, {active: true});
        await chrome.windows.update(tab.windowId, {focused: true});
        return refresh();
    }
    if (m.type === 'new') {
        const created = await chrome.tabs.create({});
        await refresh();
        send({type: 'created', id: created.id});
        return;
    }
    if (m.id !== active || !active) return;
    switch (m.type) {
        case 'go': {
            const text = m.text.trim();
            const url = /^[^\s/]+\.[^\s/]+|^localhost[:/]/i.test(text) ? 'https://' + text : text;
            if (/^https?:\/\//i.test(url)) return chrome.tabs.update(active, {url});
            return chrome.search.query({text, tabId: active});
        }
        case 'back': return chrome.tabs.goBack(active).catch(() => {});
        case 'forward': return chrome.tabs.goForward(active).catch(() => {});
        case 'reload': return chrome.tabs.reload(active);
    }
    if (!target || target.tabId !== m.id) return;
    const cdp = (method, params) => chrome.debugger.sendCommand(target, method, params);
    switch (m.type) {
        case 'touchStart': case 'touchMove': case 'touchEnd': case 'touchCancel':
            await cdp('Input.dispatchTouchEvent', {type: m.type, touchPoints: m.points});
            if (m.type === 'touchEnd') {
                const {result} = await cdp('Runtime.evaluate', {expression: `(() => {
                    let el = document.activeElement;
                    while (el?.contentDocument?.activeElement) el = el.contentDocument.activeElement;
                    return el?.matches("input:not([type=button]):not([type=submit]),textarea,iframe,frame") || el?.isContentEditable;
                })()`});
                send({type: 'keyboard', id: m.id, visible: !!result.value});
            }
            break;
        case 'text': return cdp('Input.insertText', {text: m.text});
        case 'enter': case 'delete': {
            const enter = m.type === 'enter';
            const key = {key: enter ? 'Enter' : 'Backspace', windowsVirtualKeyCode: enter ? 13 : 8};
            await cdp('Input.dispatchKeyEvent', {...key, type: 'keyDown', text: enter ? '\r' : ''});
            return cdp('Input.dispatchKeyEvent', {...key, type: 'keyUp'});
        }
    }
}
