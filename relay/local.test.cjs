const {test} = require('node:test');
const assert = require('node:assert/strict');
const {chromium} = require('playwright-core');
const {spawn} = require('node:child_process');
const {createInterface} = require('node:readline');
const {once} = require('node:events');
const {setTimeout: delay} = require('node:timers/promises');
const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const os = require('node:os');

test('local Relay syncs navigation without streaming or changing desktop layout and input', {timeout:15000}, async t => {
    const base = fs.mkdtempSync(path.join(os.tmpdir(), 'local-'));
    const browser = await chromium.launchPersistentContext(path.join(base,'Google','Chrome','User Data'), {
        executablePath:process.env.CHROMIUM, headless:true, channel:'chromium', args:['--remote-debugging-port=0']
    });
    let socket, helper;
    t.after(async () => {
        socket?.destroy();
        helper?.kill();
        await browser.close();
        fs.rmSync(base, {recursive:true, force:true});
    });
    const page = browser.pages()[0];
    const site = 'http://fixture.test/';
    await browser.route(site+'**', route => route.fulfill({contentType:'text/html',
        body:'<input><div style="height:4000px"></div><script>window.changes=0; onresize=()=>changes++</script>'}));
    await page.goto(site);
    await page.fill('input','unsaved');
    await page.evaluate(() => scrollTo(0,700));
    const state = () => page.evaluate(() => [innerWidth,innerHeight,devicePixelRatio,navigator.maxTouchPoints,
        scrollY,document.querySelector('input').value,changes]);
    const before = await state();
    const host = process.env.RELAY_BRIDGE || path.resolve(__dirname,'../windows-bridge/bin/Debug/net9.0-windows/RdpViewBridge');
    helper = spawn(host,['--relay'],{env:{...process.env,DOTNET_ROLL_FORWARD:'Major',LOCALAPPDATA:base,TMPDIR:base}});
    const lines = createInterface({input:helper.stdout});
    const messages = [];
    async function connect() {
        const [ready] = await once(lines,'line');
        const name = ready.match(/Ready: (RDPView\.Relay\.\d+)/)?.[1];
        assert(name);
        socket = net.connect(process.platform === 'win32' ? '\\\\.\\pipe\\'+name : path.join(base,'CoreFxPipe_'+name));
        await once(socket,'connect');
        let bytes = Buffer.alloc(0);
        socket.on('data', chunk => {
            bytes = Buffer.concat([bytes,chunk]);
            while (bytes.length >= 4 && bytes.length >= 4 + bytes.readUInt32LE()) {
                const end = bytes.readUInt32LE()+4;
                messages.push(JSON.parse(bytes.subarray(4,end)));
                bytes = bytes.subarray(end);
            }
        });
        send('local');
    }
    function send(type, fields = {}) {
        const body = Buffer.from(JSON.stringify({type,...fields}));
        const header = Buffer.alloc(4);
        header.writeUInt32LE(body.length);
        socket.write(Buffer.concat([header,body]));
    }
    let cursor = 0;
    async function wait(match) {
        for (let i=0; i<100; i++) {
            while (cursor < messages.length) {
                const m = messages[cursor++];
                if (match(m)) return m;
            }
            await delay(20);
        }
        assert.fail('Missing '+match+' after '+messages.map(m => m.type));
    }
    await once(lines,'line'); // Approval notice
    await connect();
    const {id,tabs} = await wait(m => m.type === 'tabs');
    assert.equal(tabs[0].url,site);
    assert.ok(tabs[0].key);
    send('size',{width:390,height:720});
    send('text',{id,text:'unexpected'});
    await page.evaluate(() => history.pushState({},'', '/desktop'));
    await wait(m => m.tabs?.[0].url === site+'desktop');
    assert.deepEqual(await state(),before);
    send('new');
    const created = await wait(m => m.type === 'created');
    assert.notEqual(created.id,id);
    send('navigate',{id:created.id,url:site+'phone'});
    await wait(m => m.tabs?.some(tab => tab.id === created.id && tab.url === site+'phone'));
    assert.equal(browser.pages()[1].url(),site+'phone');
    send('select',{id});
    await wait(m => m.type === 'tabs' && m.id === id);
    send('close',{id:created.id});
    await wait(m => m.tabs?.length === 1);
    socket.end();
    await connect();
    const again = await wait(m => m.type === 'tabs');
    assert.equal(again.tabs[0].key,tabs[0].key);
    assert.deepEqual(await state(),before);
    assert.ok(messages.every(m => ['tabs','created'].includes(m.type)));
});
