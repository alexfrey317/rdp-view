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

test('phone frames preserve fine detail, scrolling and touch coordinates', {timeout:15000}, async t => {
    const base = fs.mkdtempSync(path.join(os.tmpdir(), 'sharp-'));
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
        <style>body{margin:0;height:3000px;background:#04f}canvas{display:block;width:402px;height:100px}</style>
        <canvas width="1206" height="300"></canvas>
        <script>
            const ctx = document.querySelector('canvas').getContext('2d');
            ctx.fillStyle = 'white';
            ctx.fillRect(0,0,1206,300);
            ctx.fillStyle = 'black';
            for(let x=0;x<1206;x+=2) ctx.fillRect(x,0,1,300);
            addEventListener("touchstart", e => window.tap = [e.touches[0].clientX, e.touches[0].clientY]);
        </script>`}));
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
    let bytes = Buffer.alloc(0), phase = 'detail';
    for await (const chunk of socket) {
        bytes = Buffer.concat([bytes,chunk]);
        while (bytes.length >= 4 && bytes.length >= 4 + bytes.readUInt32LE()) {
            const end = bytes.readUInt32LE() + 4;
            const msg = JSON.parse(bytes.subarray(4,end));
            bytes = bytes.subarray(end);
            assert.notEqual(msg.type,'error',msg.message);
            if (msg.type !== 'frame') continue;
            send({type:'ack',seq:msg.seq});
            const [width,height,contrast,blue] = await page.evaluate(async data => {
                const img = new Image();
                img.src = 'data:image/jpeg;base64,' + data;
                await img.decode();
                const ctx = document.createElement('canvas').getContext('2d');
                ctx.drawImage(img,0,0);
                const pixels = ctx.getImageData(40,40,2,1).data;
                return [img.width,img.height,pixels[4]-pixels[0],pixels[2]-pixels[0]];
            },msg.data);
            if (phase === 'detail') {
                assert.deepEqual([width,height],[1206,2190]);
                assert(contrast > 180, 'single-pixel strokes blurred together');
                assert.equal(await page.evaluate(() => innerWidth),402);
                send({type:'touchStart',id:msg.id,points:[{x:117,y:319}]});
                send({type:'touchEnd',id:msg.id,points:[]});
                await page.waitForFunction(() => window.tap);
                assert.deepEqual(await page.evaluate(() => window.tap),[117,319]);
                await page.evaluate(() => scrollTo(0,850));
                phase = 'scroll';
            } else if (phase === 'scroll' && blue > 200) {
                assert.deepEqual([width,height],[1206,2190]);
                send({type:'size',width:730,height:402});
                phase = 'rotate';
            } else if (phase === 'rotate' && width === 2190 && height === 1206 && blue > 200) {
                assert.equal(await page.evaluate(() => innerWidth),730);
                return;
            }
        }
    }
    assert.fail('disconnected during ' + phase);
});
