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

test('an edge drag keeps the page sharp and an inner scroll shows intermediate positions', {timeout:15000}, async t => {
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
        <style>body{margin:0;font:15px/1.5 Arial;overflow:hidden} header{height:90px} main{height:calc(100vh - 90px);overflow:auto;overscroll-behavior:contain}h2{font-size:19px}a{color:#07f}</style><header>Groups</header><main>
        ${'<h2>Exploring the shoreline</h2><p>The trail begins near the lighthouse and follows the water for two miles. Check <a>the map</a> for more routes and information before you leave.</p>'.repeat(80)}
        </main><script>addEventListener('touchend', () => window.ended = true)</script>`}));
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
    const {setTimeout:delay} = require('node:timers/promises');
    const ready = Promise.withResolvers();
    let bytes = Buffer.alloc(0);
    const widths = [];
    socket.on('data', chunk => {
        bytes = Buffer.concat([bytes,chunk]);
        while (bytes.length >= 4 && bytes.length >= 4 + bytes.readUInt32LE()) {
            const size = 4 + bytes.readUInt32LE();
            const msg = JSON.parse(bytes.subarray(4,size));
            bytes = bytes.subarray(size);
            if (msg.type !== 'frame') continue;
            const jpeg = Buffer.from(msg.data, 'base64');
            widths.push(jpeg.readUInt16BE(jpeg.indexOf(Buffer.from([255,192]))+7));
            send({type:'ack',seq:msg.seq});
            ready.resolve(msg.id);
        }
    });
    const id = await ready.promise;
    async function drag(y, step) {
        const point = y => [{x:180,y}];
        send({type:'touchStart',id,points:point(y)});
        for (let i=1; i<=20; i++) {
            send({type:'touchMove',id,points:point(y+i*step)});
            await delay(16);
        }
        send({type:'touchEnd',id,points:[]});
        await delay(1200);
    }
    await delay(200);
    await drag(230,18);
    console.log('Stationary widths',widths);
    assert.equal(await page.locator('main').evaluate(el=>el.scrollTop),0);
    assert(widths.every(w=>w===1206),'stationary content alternates between sharp and blurry');
    widths.length=0;
    await drag(640,-18);
    console.log('Nested scroll widths',widths);
    assert(await page.locator('main').evaluate(el=>el.scrollTop>100));
    assert(widths.filter(w=>w<1206).length>=3,'no intermediate scroll frames');
    assert.equal(widths.at(-1),1206);
});
