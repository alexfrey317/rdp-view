const { chromium } = require('playwright-core');
const { createInterface } = require('node:readline');
const { once } = require('node:events');

// Only reuse bytes the phone has explicitly acknowledged. A new connection,
// rotation or dropped image can always request a self-contained frame.
function commonPrefix(a, b) {
    let i = 0;
    const end = Math.min(a.length, b.length);
    while (i + 4096 <= end && a.compare(b, i, i + 4096, i, i + 4096) === 0) i += 4096;
    while (i < end && a[i] === b[i]) i++;
    return i;
}

const origin = 'http://127.0.0.1:3191';
const clamp = (value, min, max) => Math.max(min, Math.min(max, Number(value) || 0));

async function run() {
    const input = createInterface({input: process.stdin})[Symbol.asyncIterator]();
    const browser = await chromium.launch({
        channel: process.platform === 'win32' ? 'msedge' : 'chrome',
        chromiumSandbox: true, headless: true,
        // Edge uses the browser's scale for screencast pixels, independently of the emulated page.
        args: ['--force-device-scale-factor=3'],
    });
    try {
        const context = await browser.newContext({
            isMobile: true, hasTouch: true, deviceScaleFactor: 3,
            serviceWorkers: 'block', acceptDownloads: false,
        });
        const page = await context.newPage();
        await context.route('**/*', async route => {
            const request = route.request();
            const url = new URL(request.url());
            if (url.origin !== origin || (request.isNavigationRequest() && url.pathname !== '/'))
                return route.abort();
            if (!request.isNavigationRequest()) return route.continue();
            try {
                const response = await route.fetch({maxRedirects: 0, timeout: 5000});
                if (response.status() !== 200) return route.abort();
                return route.fulfill({response});
            } catch { return route.abort(); }
        });
        context.on('page', popup => popup.close().catch(() => {}));
        let loaded = false;
        const cdp = await context.newCDPSession(page);
        const onDeck = () => page.url().split('#')[0] === origin + '/';
        let latest, previous, timer, displayScale, viewport;
        let localList = false, oversizedView;
        let chatWindow = false, ack, lastPixels;
        let navigation = false, preview;
        let surfaceMode = false, lastSurface;
        // Deck's own gesture delegates to goBack(), which also knows whether
        // the Deck screen was opened from a task or from the task list.
        function backAction(commit = false) {
            const enabled = typeof goBack === 'function' && typeof ui !== 'undefined' &&
                (ui.view === 'task' || ui.view === 'deck') &&
                !document.querySelector('#sheet:not([hidden])') && getSelection().isCollapsed;
            if (commit && enabled) goBack();
            return enabled;
        }
        async function navigate(back, x, y) {
            const selected = back ? await page.evaluate(backAction, true) : await page.evaluate(({x,y}) => {
                if (typeof ui === 'undefined' || ui.view !== 'tasks' || ui.hold ||
                    typeof openTask !== 'function' || document.querySelector('#sheet:not([hidden])')) return false;
                const row = document.elementFromPoint(x,y)?.closest('#tasks .block .row');
                if (!row || row.classList.contains('open')) return false;
                openTask(row.parentElement.dataset.id);
                return true;
            }, {x,y});
            if (!selected) return false;
            // Show the visible area without waiting for the full scroll buffer.
            clearTimeout(timer);
            await cdp.send('Page.stopScreencast');
            if (page.viewportSize().height !== viewport.height) await page.setViewportSize(viewport);
            await page.evaluate(async () => {
                if (ui.busy) await Promise.race([ui.busy.done, new Promise(done => setTimeout(done, 1200))]);
            });
            const shot = await cdp.send('Page.captureScreenshot', {
                format:'jpeg', quality:90, fromSurface:true, captureBeyondViewport:false
            });
            if (!loaded || !onDeck()) throw Error('Left Deck');
            const pixels = Buffer.from(shot.data, 'base64');
            preview = pixels.length < 2097152 ? pixels : undefined;
            await startFrames(viewport.width, viewport.height, displayScale);
            if (waiting) {
                timer = setTimeout(() => void flush(true), 2500);
                void flush();
            }
            return true;
        }
        let sequence = 0, pane = 0, paneKey;
        let waiting = false, refreshAt = 0;
        let writing = Promise.resolve();
        function flush(heartbeat = false) {
            writing = writing.then(() => sendLatest(heartbeat));
            return writing;
        }
        function readLayout() {
            return page.evaluate(({local, chat}) => {
                const e = document.activeElement;
                const editing = e.isContentEditable || e.matches('textarea,input:not([type=checkbox]):not([type=file])');
                if (document.querySelector('#sheet:not([hidden]), #toast.on')) return {editing};
                const messages = document.querySelector('#mlist');
                if (chat && messages?.clientHeight && !document.querySelector('#findbar:not([hidden])')) {
                    const rect = messages.getBoundingClientRect();
                    const top = Math.round(rect.top);
                    const bottom = Math.round(innerHeight - rect.bottom);
                    const above = Math.max(0, Math.round(messages.scrollTop));
                    const below = Math.max(0, messages.scrollHeight - messages.clientHeight - above);
                    // When a conversation gets shorter the scrollHeight includes empty space.
                    const last = [...messages.children].reverse().find(e => e.offsetHeight);
                    const content = last ? Math.ceil(messages.scrollTop + last.getBoundingClientRect().bottom -
                        rect.top + parseFloat(getComputedStyle(last).marginBottom) +
                        parseFloat(getComputedStyle(messages).paddingBottom)) : 0;
                    return {editing, top, bottom, above, below, height:top + bottom + content,
                        key:typeof ui === 'undefined' ? null : ui.pane};
                }
                const list = document.querySelector('#view-tasks');
                const footer = list?.querySelector('.newwrap');
                if (!local || editing || !footer?.offsetHeight)
                    return {editing};
                const top = Math.round(list.getBoundingClientRect().top);
                const bottom = footer.offsetHeight;
                const height = list.scrollHeight > list.clientHeight
                    ? top + list.scrollHeight : Math.ceil(footer.getBoundingClientRect().bottom);
                return {editing, top, bottom, height};
            }, {local:localList, chat:chatWindow});
        }
        let lastGeometry;
        const geometry = l => JSON.stringify([l.key, l.top, l.bottom, l.above, l.below]);
        // One pending request bounds the stream on slow links. Keep only the newest paint.
        async function sendLatest(heartbeat) {
            if (!waiting) return;
            if (preview && loaded && onDeck()) {
                waiting = false;
                clearTimeout(timer);
                const pixels = preview;
                preview = undefined;
                lastPixels = undefined;
                await reply(await page.evaluate(backAction) ? 64 : 0, pixels);
                return;
            }
            // Only an already-displayed image can be acknowledged without an image.
            if (!loaded || !onDeck() || (heartbeat && !latest)) {
                waiting = false;
                loaded = false;
                clearTimeout(timer);
                await reply(2);
                return;
            }
            if (!heartbeat && (!latest || (latest === previous && Date.now() < refreshAt))) return;
            waiting = false;
            clearTimeout(timer);
            try {
                const layout = await readLayout();
                if (!onDeck() || !loaded) throw Error('Left Deck');
                const {editing, top, bottom, height} = layout;
                const chat = layout.above !== undefined;
                if (chat && layout.key !== paneKey) {
                    paneKey = layout.key;
                    pane++;
                }
                // Bound the working set even for very long transcripts. Leave overlap
                // so that the phone can keep scrolling while another window arrives.
                const limit = Math.floor(10500000 / (viewport.width * displayScale ** 2));
                const view = JSON.stringify([chat, layout.key, height]);
                if (oversizedView !== view) oversizedView = undefined;
                const buffered = !oversizedView && chat && top >= 0 && bottom >= 0 &&
                    Math.min(height, limit) > viewport.height + 80;
                const expand = !oversizedView && !chat && height > viewport.height && top > 0 && top < 256 && bottom < 256 &&
                    height <= 3200 && height * viewport.width * displayScale ** 2 <= 12000000;
                const extra = viewport.height < 640 ? 420 : 1350;
                const target = buffered ? Math.min(height, limit, viewport.height + extra) :
                    expand ? height : viewport.height;
                if (page.viewportSize().height !== target) {
                    await resize(target);
                    return;
                }
                const current = geometry(layout);
                // A pane change or live output may have moved content since Edge
                // queued the image. Discard any in-flight paints from the old layout.
                if (buffered && lastGeometry && current !== lastGeometry) {
                    await resize(target);
                    return;
                }
                const image = latest;
                const changed = image !== previous || current !== lastGeometry || Date.now() >= refreshAt;
                let pixels = changed ? Buffer.from(image, 'base64') : undefined;
                if ((expand || buffered) && pixels && pixels.length + 29 > 2097152) {
                    oversizedView = view;
                    await resize(viewport.height);
                    return;
                }
                if (pixels && pixels.length + 13 > 2097152) {
                    // Photo-heavy pages can exceed the receiver's 2 MiB buffer.
                    pixels = await page.screenshot({type:'jpeg', quality:75, scale:'css', timeout:3000});
                    if (!loaded || !onDeck() || pixels.length + 13 > 2097152) throw Error('Invalid fallback image');
                }
                let status = editing ? 1 : 0;
                const parts = [];
                if (pixels && chatWindow) {
                    const prefix = lastPixels && ack === sequence ? commonPrefix(lastPixels, pixels) : 0;
                    const header = Buffer.alloc(12);
                    header.writeUInt32BE(++sequence);
                    header.writeUInt32BE(prefix ? ack : 0, 4);
                    header.writeUInt32BE(prefix, 8);
                    parts.push(header);
                    lastPixels = pixels;
                    pixels = pixels.subarray(prefix);
                    status |= 128;
                }
                if (buffered && pixels) {
                    const meta = Buffer.alloc(16);
                    meta.writeUInt16BE(top);
                    meta.writeUInt16BE(bottom, 2);
                    meta.writeUInt32BE(pane, 4);
                    meta.writeUInt32BE(layout.above, 8);
                    meta.writeUInt32BE(layout.below, 12);
                    parts.push(meta);
                    status |= 4;
                } else if (expand && pixels) {
                    status |= 3;
                    parts.push(Buffer.from([top, bottom]));
                }
                if (pixels && navigation && await page.evaluate(backAction)) status |= 64;
                await reply(status, pixels ? Buffer.concat([...parts, pixels]) : undefined);
                if (pixels) refreshAt = Date.now() + 10000;
                lastGeometry = current;
                previous = image;
            } catch {
                loaded = false;
                await reply(2);
            }
        }
        cdp.on('Page.screencastFrame', ({data, sessionId}) => {
            cdp.send('Page.screencastFrameAck', {sessionId}).catch(() => {});
            if (!loaded || !onDeck()) return;
            // Edge may still deliver the previous viewport immediately after a resize.
            const size = page.viewportSize();
            const png = Buffer.from(data.slice(0, 32), 'base64');
            if (png.readUInt32BE(16) !== size.width * displayScale ||
                png.readUInt32BE(20) !== size.height * displayScale) return;
            latest = data;
            if (waiting) void flush();
        });
        async function resize(height) {
            await cdp.send('Page.stopScreencast');
            if (height !== page.viewportSize().height) await page.setViewportSize({width: viewport.width, height});
            await startFrames(viewport.width, height, displayScale, true);
            waiting = true;
            timer = setTimeout(() => void flush(true), 2500);
            if (latest) void flush();
        }
        async function startFrames(width, height, scale, repaint = false) {
            displayScale = scale;
            // The compositor can initially return the old surface padded with blank
            // rows. Force composition before streaming from a new scroll position.
            if (repaint) await cdp.send('Page.captureScreenshot', {
                format:'jpeg', quality:1, fromSurface:true, captureBeyondViewport:false
            });
            // Discard any frames from the old stream that arrived during composition.
            lastGeometry = previous = latest = undefined;
            await cdp.send('Page.startScreencast', {
                format:'png', maxWidth:width * scale, maxHeight:height * scale
            });
        }
        async function loadDeck() {
            const response = await page.goto(origin, {timeout: 6000});
            if (!response.ok() || !await page.locator('#app #deckbtn').count())
                throw Error('Deck unavailable');
            await page.addStyleTag({content:'#mlist::-webkit-scrollbar{display:none}*,*::before,*::after{animation:none!important;transition:none!important;scroll-behavior:auto!important}'});
            // The regular one-second poll is fine while idle. During a live
            // turn reuse Deck's coalescing refresh, only for the visible chat.
            await page.evaluate(() => {
                if (typeof refresh !== 'function' || typeof ui === 'undefined' ||
                    typeof mobile === 'undefined') return;
                setInterval(() => {
                    if (ui.view === 'task' && ui.mobile && !ui.busy &&
                        mobile.live?.working && document.querySelector('#mlist')?.clientHeight)
                        refresh();
                }, 250);
            });
            loaded = true;
        }
        for await (const line of input) {
            const event = JSON.parse(line);
            const size = page.viewportSize();
            const x = clamp(event.x, 0, size.width - 1);
            const y = clamp(event.y, 0, size.height - 1);
            try {
                if (loaded && !onDeck()) loaded = false;
                if (event.type === 'reload' || event.type === 'frame' || event.type === 'surface') {
                    clearTimeout(timer);
                    await writing;
                }
                switch (event.type) {
                    case 'surface': {
                        const token = Buffer.from(event.token, 'hex');
                        if (token.length !== 16) throw Error('Invalid request');
                        const width = Math.round(clamp(event.width, 240, 1400));
                        const height = Math.round(clamp(event.height, 120, 1600));
                        if (!surfaceMode) {
                            waiting = loaded = false;
                            await cdp.send('Page.stopScreencast');
                            surfaceMode = true;
                        }
                        const fresh = !loaded || event.fresh === true;
                        if (size.width !== width || size.height !== height)
                            await page.setViewportSize({width, height});
                        if (fresh) {
                            lastSurface = undefined;
                            await loadDeck();
                        }
                        const state = await page.evaluate(require('./surface.cjs'), {action:event.action, fresh});
                        if (!onDeck()) throw Error('Left Deck');
                        const body = state && JSON.stringify(state);
                        if (body && body !== lastSurface) {
                            let data = Buffer.from(body);
                            if (event.gzip && data.length > 1024) {
                                const compressed = require('node:zlib').gzipSync(data, {level: 2});
                                data = Buffer.from('!' + compressed.toString('base64'));
                            }
                            if (data.length + token.length >= 2097152) throw Error('Layout too large');
                            await reply(6, Buffer.concat([token, data]));
                            lastSurface = body;
                        } else await reply(6, token);
                        break;
                    }
                    case 'frame': {
                        if (surfaceMode) surfaceMode = loaded = false;
                        const width = Math.round(clamp(event.width, 240, 1400));
                        const height = Math.round(clamp(event.height, 120, 1600));
                        const scale = Math.round(clamp(event.scale ?? 3, 1, 3));
                        const resized = width !== viewport?.width || height !== viewport?.height ||
                            localList !== !!event.localList || chatWindow !== (event.chatWindow === true);
                        navigation = event.navigation === true;
                        chatWindow = event.chatWindow === true;
                        ack = event.ack;
                        if (chatWindow && ack !== sequence) previous = undefined;
                        viewport = {width, height};
                        localList = !!event.localList;
                        if (!loaded || resized || displayScale !== scale) {
                            await cdp.send('Page.stopScreencast');
                            preview = undefined;
                            oversizedView = undefined;
                            lastPixels = undefined;
                            paneKey = undefined;
                            const keepingChat = loaded && chatWindow && size.width === width &&
                                size.height > height && (await readLayout()).above !== undefined;
                            const initialHeight = keepingChat ? Math.max(height, Math.min(
                                height + (height < 640 ? 420 : 1350), Math.floor(10500000 / (width * scale ** 2)))) : height;
                            await page.setViewportSize({width, height:initialHeight});
                            if (!loaded) await loadDeck();
                            await startFrames(width, initialHeight, scale, keepingChat);
                        }
                        waiting = true;
                        clearTimeout(timer);
                        const delay = latest ? 400 : 2500;
                        timer = setTimeout(() => void flush(true), delay);
                        await flush();
                        break;
                    }
                    case 'reload':
                        loaded = false;
                        if (waiting) {
                            waiting = false;
                            await reply(0);
                        }
                        break;
                    case 'back':
                        if (loaded && navigation) {
                            writing = writing.then(() => navigate(true));
                            await writing;
                        }
                        break;
                    case 'shift': {
                        if (!loaded || !chatWindow || !pane || event.pane !== pane || size.height <= viewport.height) break;
                        // Serialize the scroll with frame selection. Restart capture only
                        // after scrolling, so even identical-looking rows get new coordinates.
                        writing = writing.then(async () => {
                            // Leave room between the two 30% prefetch zones so applying
                            // a shift cannot immediately request one in reverse.
                            const step = Math.floor((size.height - viewport.height) * 0.37);
                            const moved = await page.evaluate(({above, dy, key, end}) => {
                                const list = document.querySelector('#mlist');
                                if (!list?.clientHeight || Math.round(list.scrollTop) !== above ||
                                    document.querySelector('#sheet:not([hidden])') ||
                                    (typeof ui !== 'undefined' && ui.pane !== key)) return false;
                                list.scrollTop = end ? list.scrollHeight : list.scrollTop + Math.round(dy);
                                return Math.round(list.scrollTop) !== above;
                            }, {above:event.above, dy:clamp(event.dy, -step, step), key:paneKey, end:event.latest === true});
                            if (!moved) return;
                            await cdp.send('Page.stopScreencast');
                            await startFrames(size.width, size.height, displayScale, true);
                            if (waiting && latest) void flush();
                        });
                        await writing;
                        if (waiting) {
                            clearTimeout(timer);
                            timer = setTimeout(() => void flush(true), latest ? 400 : 2500);
                        }
                        break;
                    }
                    case 'tap': {
                        // A double tap can straddle a switch to a sheet or a different view.
                        const listHeight = size.height === viewport?.height ? 0 : size.height;
                        if (!loaded || (localList && event.listHeight !== undefined && event.listHeight !== listHeight)) break;
                        // Two taps can arrive before the next paint resizes the viewport.
                        if (listHeight && event.pane && event.pane !== pane) break;
                        if (listHeight && !await page.evaluate(({isChat, above, key}) => {
                            if (document.querySelector('#sheet:not([hidden]), #toast.on')) return false;
                            if (!isChat) return !!document.querySelector('#view-tasks .newwrap')?.offsetHeight;
                            const list = document.querySelector('#mlist');
                            return !!list?.clientHeight && Math.round(list.scrollTop) === above &&
                                (typeof ui === 'undefined' || ui.pane === key);
                        }, {isChat:!!event.pane, above:event.above, key:paneKey})) break;
                        if (navigation && !event.pane) {
                            // Don't attach a new layout to an in-flight paint of the task list.
                            writing = writing.then(() => navigate(false, x, y));
                            if (await writing) break;
                        }
                        await page.touchscreen.tap(x, y);
                        break;
                    }
                    case 'scroll':
                        if (loaded) {
                            await cdp.send('Input.dispatchMouseEvent', {
                                type: 'mouseWheel', x, y,
                                deltaX: clamp(event.dx, -1600, 1600), deltaY: clamp(event.dy, -1600, 1600)
                            });
                        }
                        break;
                    case 'text':
                        if (loaded && typeof event.text === 'string') {
                            if (event.text === '\n') await page.keyboard.press('Enter');
                            else await page.keyboard.insertText(event.text);
                        }
                        break;
                    case 'backspace': if (loaded) await page.keyboard.press('Backspace'); break;
                }
            } catch {
                if (['shift', 'tap', 'back'].includes(event.type)) writing = Promise.resolve();
                loaded = false;
                if (event.type === 'surface' && /^[a-f0-9]{32}$/i.test(event.token)) {
                    await reply(7, Buffer.from(event.token, 'hex'));
                } else if (event.type === 'frame' || waiting) {
                    waiting = false;
                    clearTimeout(timer);
                    await reply(2);
                }
            }
        }
    } finally {
        await browser.close();
    }
}

async function reply(status, pixels = Buffer.alloc(0)) {
    const header = Buffer.alloc(5);
    header.writeUInt32BE(1 + pixels.length);
    header[4] = status;
    if (!process.stdout.write(Buffer.concat([header, pixels]))) await once(process.stdout, 'drain');
}
run().catch(() => process.exit(1));
