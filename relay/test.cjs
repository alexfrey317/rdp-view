// Linux integration test. A temporary Chromium profile talks to the real native host.
const {chromium} = require('playwright-core');
const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const http = require('node:http');
const assert = require('node:assert/strict');
const {once} = require('node:events');
const {createHash} = require('node:crypto');
const {setTimeout: delay} = require('node:timers/promises');

async function test() {
    const profile = fs.mkdtempSync('/tmp/relay-test-');
    const extension = path.resolve(__dirname, 'extension');
    const id = createHash('sha256').update(extension).digest('hex').slice(0,32)
        .replace(/./g, x => String.fromCharCode(97 + parseInt(x,16)));
    const hosts = path.join(profile, 'NativeMessagingHosts');
    fs.mkdirSync(hosts);
    const host = path.resolve(__dirname, '../windows-bridge/bin/Debug/net9.0-windows/RdpViewBridge');
    fs.writeFileSync(path.join(hosts, 'com.rdpview.relay.json'), JSON.stringify({
        name: 'com.rdpview.relay', description: 'Relay', path: host, type: 'stdio',
        allowed_origins: ['chrome-extension://' + id + '/']
    }));
    const server = http.createServer((req,res) => {
        res.setHeader('Content-Type', 'text/html');
        res.end('<meta name="viewport" content="width=device-width"><title>Fixture</title><input style="font-size:20px"><div style="height:3000px;background:linear-gradient(red,blue)"></div>');
    }).listen(0, '127.0.0.1');
    await once(server,'listening');
    let browser, socket;
    try {
        browser = await chromium.launchPersistentContext(profile, {
            executablePath: process.env.CHROMIUM, headless: true, channel: 'chromium',
            env: {...process.env, DOTNET_ROLL_FORWARD: 'Major', TMPDIR: profile},
            args: ['--disable-extensions-except=' + extension, '--load-extension=' + extension]
        });
        const page = browser.pages()[0];
        await page.goto('http://127.0.0.1:' + server.address().port);
        await page.fill('input','desktop');
        await page.locator('input').blur();
        for (let i = 0; i < 60 && !socket; i++) {
            const pipe = fs.readdirSync(profile).find(f => f.startsWith('CoreFxPipe_RDPView.Relay.'));
            if (pipe) socket = net.connect(path.join(profile,pipe));
            else await delay(50);
        }
        assert(socket, 'Chrome did not launch the native host');
        await once(socket, 'connect');
        let bytes = Buffer.alloc(0);
        const received = [];
        let acknowledge = true;
        const send = message => {
            const body = Buffer.from(JSON.stringify(message));
            const length = Buffer.alloc(4);
            length.writeUInt32LE(body.length);
            socket.write(Buffer.concat([length, body]));
        };
        socket.on('data', chunk => {
            bytes = Buffer.concat([bytes,chunk]);
            while (bytes.length >= 4 && bytes.length >= 4 + bytes.readUInt32LE()) {
                const end = bytes.readUInt32LE() + 4;
                const msg = JSON.parse(bytes.subarray(4,end));
                bytes = bytes.subarray(end);
                received.push(msg);
                if (acknowledge && msg.seq) send({type:'ack',seq:msg.seq});
            }
        });
        async function wait(match) {
            for (let i = 0; i < 150; i++) {
                const found = received.find(match);
                if (found) return found;
                await delay(20);
            }
            throw Error(JSON.stringify(received.map(({data,...m}) => m)));
        }
        // Reproduce Chromium not emitting a screencast frame until the next repaint.
        const worker = browser.serviceWorkers()[0];
        await worker.evaluate(() => {
            const dispatch = chrome.debugger.sendCommand.bind(chrome.debugger);
            chrome.debugger.sendCommand = (tab, method, params) => {
                if (method !== 'Page.startScreencast') return dispatch(tab, method, params);
                chrome.debugger.sendCommand = dispatch;
                globalThis.start = () => dispatch(tab, method, params);
                return Promise.resolve();
            };
        });
        send({type:'size',width:390,height:720});
        const {id: tab} = await wait(m => m.type === 'tabs');
        const frame = await wait(m => m.type === 'frame' && m.id === tab);
        await worker.evaluate(() => globalThis.start());
        assert.equal(Buffer.from(frame.data,'base64').readUInt16BE(),0xffd8);
        assert.equal(await page.evaluate(() => innerWidth),390);
        send({type:'touchStart', id:tab, points:[{x:120,y:20}]});
        send({type:'touchEnd', id:tab, points:[]});
        await wait(m => m.type === 'keyboard' && m.visible);
        send({type:'text',id:tab,text:' mobile'});
        await page.waitForFunction(() => document.querySelector('input').value === 'desktop mobile', null, {timeout:2000});
        console.log('Live viewport, JPEG, touch and editing passed');
        received.length = 0;
        acknowledge = false;
        send({type:'touchStart',id:tab,points:[{x:150,y:540}]});
        for (let y = 510; y > 280; y -= 30) {
            send({type:'touchMove',id:tab,points:[{x:150,y}]});
            await delay(16);
        }
        send({type:'touchEnd',id:tab,points:[]});
        await page.waitForFunction(() => scrollY > 60, null, {timeout:2000});
        await wait(() => received.filter(m => m.seq).length === 2);
        await delay(100);
        const frames = received.filter(m => m.seq);
        assert.equal(frames.length, 2);
        acknowledge = true;
        for (const {seq} of frames) send({type:'ack',seq});
        await wait(m => m.seq > frames[1].seq);
        console.log('Scrolling and two-frame backpressure passed');
        send({type:'new'});
        const next = await wait(m => m.type === 'tabs' && m.tabs.length === 2);
        assert.notEqual(next.id,tab);
        send({type:'go', id:next.id, text:page.url() + '/second'});
        await wait(m => m.type === 'frame' && m.id === next.id);
        received.length = 0;
        send({type:'select', id:tab});
        await wait(m => m.type === 'frame' && m.id === tab);
        send({type:'close', id:next.id});
        await wait(m => m.type === 'tabs' && m.tabs.length === 1);
        received.length = 0;
        const other = await browser.newPage();
        await other.goto(page.url() + 'desktop');
        await wait(m => m.type === 'frame' && m.id !== tab);
        await page.bringToFront();
        await wait(m => m.type === 'frame' && m.id === tab);
        console.log('Desktop tab changes reflected on phone');
        socket.end();
        await page.waitForFunction(() => innerWidth !== 390, null, {timeout:3000});
        assert.equal(await page.inputValue('input'), 'desktop mobile');
        console.log('Tab creation, navigation, switching, closing and layout restoration passed');
    } finally {
        socket?.destroy();
        await browser?.close();
        server.close();
        fs.rmSync(profile,{recursive:true,force:true});
    }
}
test().catch(e => {console.error(e); process.exitCode = 1;});
