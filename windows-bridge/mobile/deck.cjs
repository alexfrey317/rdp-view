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
        let previous;
        let refreshAt = 0;
        for await (const line of input) {
            const event = JSON.parse(line);
            const size = page.viewportSize();
            const x = clamp(event.x, 0, size.width - 1);
            const y = clamp(event.y, 0, size.height - 1);
            try {
                if (loaded && page.url().split('#')[0] !== origin + '/') loaded = false;
                switch (event.type) {
                    case 'frame': {
                        const width = Math.round(clamp(event.width, 240, 1400));
                        const height = Math.round(clamp(event.height, 120, 1600));
                        if (width !== size.width || height !== size.height)
                            await page.setViewportSize({width, height});
                        if (!loaded) {
                            const response = await page.goto(origin, {timeout: 6000});
                            if (!response.ok() || !await page.locator('#app #deckbtn').count())
                                throw Error('Deck unavailable');
                            loaded = true;
                            previous = undefined;
                        }
                        const editing = await page.evaluate(() => {
                            const e = document.activeElement;
                            return e.isContentEditable || e.matches('textarea,input:not([type=checkbox]):not([type=file])');
                        });
                        const jpeg = await page.screenshot({type: 'jpeg', quality: 82, timeout: 3000});
                        if (page.url().split('#')[0] !== origin + '/') throw Error('Left Deck');
                        if (jpeg.length >= 2097152) throw Error('Frame too large');
                        const unchanged = previous?.equals(jpeg) && Date.now() < refreshAt;
                        await reply(editing ? 1 : 0, unchanged ? undefined : jpeg);
                        if (!unchanged) refreshAt = Date.now() + 2000;
                        previous = jpeg;
                        break;
                    }
                    case 'reload': loaded = false; break;
                    case 'tap': if (loaded) await page.touchscreen.tap(x, y); break;
                    case 'scroll':
                        if (loaded) {
                            await page.mouse.move(x, y);
                            await page.mouse.wheel(clamp(event.dx, -1600, 1600), clamp(event.dy, -1600, 1600));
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
                if (event.type === 'frame') await reply(2);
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
