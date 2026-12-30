// Exercise the actual encoded frames with a disposable browser and a phone-sized viewport.
const {chromium} = require('playwright-core');
const {spawn} = require('node:child_process');
const {once} = require('node:events');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const net = require('node:net');
const {createInterface} = require('node:readline');
const {test} = require('node:test');

test('swipes keep input current and bound queued image bytes on a slow link', {timeout:15000}, async t => {
    const base = fs.mkdtempSync(path.join(os.tmpdir(), 'speed-'));
    const host = process.env.RELAY_BRIDGE || path.resolve(__dirname, '../windows-bridge/bin/Debug/net9.0-windows/RdpViewBridge');
    const profile = path.join(base, 'Google', 'Chrome', 'User Data');
    let socket, helper, browser;
    t.after(async () => {
        socket?.destroy();
        helper?.kill();
        await browser?.close();
        fs.rmSync(base, {recursive:true, force:true});
    });
    browser = await chromium.launchPersistentContext(profile, {
        executablePath:process.env.CHROMIUM, headless:true, channel:'chromium',
        args:['--remote-debugging-port=0', '--force-device-scale-factor=1']
    });
    const page = browser.pages()[0];
    await page.route('http://fixture.test/', route => route.fulfill({contentType:'text/html', body:`
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <style>body{font:15px/1.5 Arial;margin:18px}h2{font-size:19px}a{color:#07f}</style>
        ${'<h2>Exploring the shoreline</h2><p>The trail begins near the lighthouse and follows the water for two miles. Check <a>the map</a> for more routes and information before you leave.</p>'.repeat(80)}
        <script>addEventListener('touchend', () => window.ended = true)</script>`}));
    await page.goto('http://fixture.test/');
    helper = spawn(host, ['--relay'], {
        env:{...process.env, DOTNET_ROLL_FORWARD:'Major', LOCALAPPDATA:base, TMPDIR:base},
        stdio:['ignore','pipe','inherit']
    });
    const lines = createInterface({input:helper.stdout});
    let name;
    for await (const line of lines) {
        name = line.match(/Ready: (RDPView\.Relay\.\d+)/)?.[1];
        if (name) break;
    }
    assert(name, 'isolated helper failed to start');
    socket = net.connect(process.platform === 'win32' ? '\\\\.\\pipe\\' + name : path.join(base,'CoreFxPipe_' + name));
    await once(socket, 'connect');
    function send(message) {
        const body = Buffer.from(JSON.stringify(message));
        const header = Buffer.alloc(4);
        header.writeUInt32LE(body.length);
        socket.write(Buffer.concat([header, body]));
    }
    send({type:'size',width:402,height:730});
    // Model a serial 8 Mbit/s downlink plus 50 ms round trip. Chrome and
    // the bridge run normally. Only phone acknowledgements are delayed.
    const {setTimeout:delay} = require('node:timers/promises');
    const ready = Promise.withResolvers();
    let bytes = Buffer.alloc(0), available = 0, start, end;
    const frames = [], pending = new Set();
    t.after(() => { for (const timer of pending) clearTimeout(timer); });
    socket.on('data', chunk => {
        bytes = Buffer.concat([bytes,chunk]);
        while (bytes.length >= 4 && bytes.length >= 4 + bytes.readUInt32LE()) {
            const size = 4 + bytes.readUInt32LE();
            const msg = JSON.parse(bytes.subarray(4,size));
            bytes = bytes.subarray(size);
            if (msg.type !== 'frame') continue;
            const jpeg = Buffer.from(msg.data, 'base64');
            const width = jpeg.readUInt16BE(jpeg.indexOf(Buffer.from([255,192]))+7);
            const now = performance.now();
            available = Math.max(available, now) + size/1000;
            const timer = setTimeout(() => {
                pending.delete(timer);
                if (socket.writable) send({type:'ack',seq:msg.seq});
                ready.resolve(msg.id);
            },available-now+50);
            pending.add(timer);
            if (start) frames.push({width, size, at:now, delay:available-now});
        }
    });
    const id = await ready.promise;
    await delay(200);
    start = performance.now();
    send({type:'touchStart',id,points:[{x:170,y:650}]});
    for (let i=1; i<=100; i++) {
        send({type:'touchMove',id,points:[{x:170,y:650-i*5}]});
        await delay(8);
    }
    end = performance.now();
    send({type:'touchEnd',id,points:[]});
    await page.waitForFunction(() => window.ended, null, {timeout:4000});
    const lag = Math.round(performance.now()-end);
    await delay(2000);
    const motion = frames.filter(f => f.at < end);
    const maxBytes = Math.max(...motion.map(f => f.size));
    const maxDelay = Math.round(Math.max(...motion.map(f => f.delay)));
    console.log({lagMs:lag, motionFrames:motion.length, maxBytes, maxQueuedMs:maxDelay});
    assert(await page.evaluate(() => scrollY > 200));
    assert(lag < 300, 'queued touch events delayed finger-up');
    assert(motion.length >= 5, 'too few updates while dragging');
    assert(maxBytes < 50000, 'large frames compete with the swipe');
    assert(maxDelay < 100, 'stale motion built up on the wire');
    assert.equal(frames.at(-1).width,1206,'full resolution did not return');
});
