const { chromium } = require('playwright-core');
const { createInterface } = require('node:readline');
const { once } = require('node:events');

const origin = 'http://127.0.0.1:3191';
const clamp = (value, min, max) => Math.max(min, Math.min(max, Number(value) || 0));

async function run() {
    const input = createInterface({input: process.stdin})[Symbol.asyncIterator]();
    const browser = await chromium.launch({
        channel: process.platform === 'win32' ? 'msedge' : 'chrome',
        chromiumSandbox: true, headless: true,
    });
    try {
        const context = await browser.newContext({
            isMobile: true, hasTouch: true, deviceScaleFactor: 2,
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
        let latest, previous, timer, sharp;
        let movingUntil = 0;
        let waiting = false, refreshAt = 0;
        let writing = Promise.resolve();
        function flush(heartbeat = false) {
            writing = writing.then(() => sendLatest(heartbeat));
            return writing;
        }
        // One pending request bounds the stream on slow links. Keep only the newest paint.
        async function sendLatest(heartbeat) {
            if (!waiting) return;
            // Only an already-displayed image can be acknowledged without a JPEG.
            if (!loaded || !onDeck() || (heartbeat && !latest)) {
                waiting = false;
                loaded = false;
                clearTimeout(timer);
                await reply(2);
                return;
            }
            const moving = Date.now() < movingUntil;
            if (!heartbeat && (!latest || (latest === previous && (moving || sharp) && Date.now() < refreshAt))) return;
            waiting = false;
            clearTimeout(timer);
            try {
                const editing = await page.evaluate(() => {
                    const e = document.activeElement;
                    return e.isContentEditable || e.matches('textarea,input:not([type=checkbox]):not([type=file])');
                });
                if (!onDeck() || !loaded) throw Error('Left Deck');
                const image = latest;
                let jpeg;
                if (!moving && (!sharp || image !== previous)) {
                    // High-resolution capture repaints the page. Ignore the intermediate scaled paints.
                    await cdp.send('Page.stopScreencast');
                    const still = await page.screenshot({type:'jpeg', quality:93, scale:'device', timeout:3000});
                    await cdp.send('Page.startScreencast', {format:'jpeg', quality:72});
                    if (!loaded || !onDeck()) throw Error('Left Deck');
                    if (!sharp?.equals(still) || Date.now() >= refreshAt) jpeg = still;
                    sharp = still;
                } else if (image !== previous || Date.now() >= refreshAt) {
                    if (image !== previous) sharp = undefined;
                    jpeg = sharp || Buffer.from(image, 'base64');
                }
                if (jpeg && jpeg.length >= 2097152) throw Error('Frame too large');
                await reply(editing ? 1 : 0, jpeg);
                if (jpeg) refreshAt = Date.now() + 2000;
                previous = image;
            } catch {
                loaded = false;
                await reply(2);
            }
        }
        cdp.on('Page.screencastFrame', ({data, sessionId}) => {
            cdp.send('Page.screencastFrameAck', {sessionId}).catch(() => {});
            if (!loaded || !onDeck()) return;
            latest = data;
            if (waiting) void flush();
        });
        async function startFrames() {
            previous = latest = sharp = undefined;
            movingUntil = 0;
            await cdp.send('Page.startScreencast', {format:'jpeg', quality:72});
        }
        for await (const line of input) {
            const event = JSON.parse(line);
            const size = page.viewportSize();
            const x = clamp(event.x, 0, size.width - 1);
            const y = clamp(event.y, 0, size.height - 1);
            try {
                if (loaded && !onDeck()) loaded = false;
                if (['scroll', 'text', 'backspace', 'tap'].includes(event.type))
                    movingUntil = Date.now() + 220;
                if (event.type === 'reload' || event.type === 'frame') {
                    clearTimeout(timer);
                    await writing;
                }
                switch (event.type) {
                    case 'frame': {
                        const width = Math.round(clamp(event.width, 240, 1400));
                        const height = Math.round(clamp(event.height, 120, 1600));
                        const resized = width !== size.width || height !== size.height;
                        if (!loaded || resized) {
                            await cdp.send('Page.stopScreencast');
                            if (resized) await page.setViewportSize({width, height});
                            if (!loaded) {
                                const response = await page.goto(origin, {timeout: 6000});
                                if (!response.ok() || !await page.locator('#app #deckbtn').count())
                                    throw Error('Deck unavailable');
                                loaded = true;
                            }
                            await startFrames();
                        }
                        waiting = true;
                        clearTimeout(timer);
                        const delay = !latest ? 2500 : sharp ? 400 : Math.max(1, movingUntil - Date.now() + 5);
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
                    case 'tap': if (loaded) await page.touchscreen.tap(x, y); break;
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
                loaded = false;
                if (event.type === 'frame' || waiting) {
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

async function reply(status, jpeg = Buffer.alloc(0)) {
    const header = Buffer.alloc(5);
    header.writeUInt32BE(1 + jpeg.length);
    header[4] = status;
    if (!process.stdout.write(Buffer.concat([header, jpeg]))) await once(process.stdout, 'drain');
}
run().catch(() => process.exit(1));
