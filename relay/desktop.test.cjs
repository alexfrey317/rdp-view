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

test('WebKit renders PC content and edits Chrome without running site scripts or making requests', {timeout:30000}, async t => {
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
    const fixture = `<main><h1>Issue</h1><pre>+ added</pre><p>Before</p>
        <input type="hidden" value="internal"><input type="password" value="hidden-value">
        <input type="text" value="existing-draft"><form><textarea placeholder="Comment"></textarea>
        <button>Save</button></form><a href="/next?code=private">Jump</a>
        <select><option>First</option><option>Second</option></select>
        <div hidden>invisible</div><div style="display:none">secret-text</div>
        ${'<div>Some page content.</div>'.repeat(90)}
        <script>document.querySelector("form").onsubmit=e=>{
            e.preventDefault(); document.querySelector("p").textContent=document.querySelector("textarea").value;
        }</script></main>`;
    await browser.route(site+'**', route => route.fulfill({contentType:'text/html',body:fixture}));
    await page.goto(site);
    const before = await page.evaluate(()=>[innerWidth,innerHeight,navigator.maxTouchPoints]);
    const mobile = await require('playwright-core').webkit.launch();
    t.after(()=>mobile.close());
    const phone = await mobile.newPage({viewport:{width:390,height:844},isMobile:true});
    const requests=[];
    phone.on('request',r=>requests.push(r.url()));
    await phone.exposeFunction('action',message=>send('action',{id,...message}));
    await phone.setContent(fs.readFileSync(path.join(__dirname,'../ios-app/Sources/RelayPage.html'),'utf8'));
    await phone.evaluate(()=>window.webkit={messageHandlers:{relay:{postMessage:window.action}}});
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
        send('local',{desktop:true});
    }
    function send(type, fields = {}) {
        const body = Buffer.from(JSON.stringify({type,...fields}));
        const header = Buffer.alloc(4);
        header.writeUInt32LE(body.length);
        socket.write(Buffer.concat([header,body]));
    }
    let cursor = 0;
    async function wait(match) {
        for (let i=0; i<250; i++) {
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
    const {id,desktop} = await wait(m=>m.type==='tabs');
    assert.equal(desktop,true);
    const first = await wait(m=>m.type==='content');
    assert.equal(first.id,id);
    assert.doesNotMatch(first.content,/private|internal|existing-draft|hidden-value|invisible|secret-text|onsubmit|password/);
    const render = m => phone.evaluate(({document,content,loader})=>window.render(document,content,loader),m);
    await render(first);
    assert.equal(await phone.locator("h1").innerText(),"Issue");
    await phone.evaluate(()=>scrollTo(0,700));
    send('select',{id,selection:1});
    const again = await wait(m=>m.type==='content' && m.selection===1);
    await render(again);
    assert.equal(await phone.evaluate(()=>scrollY),700);
    assert.equal(await page.evaluate(()=>scrollY),0);
    await phone.locator("textarea").fill("Updated from WebKit");
    await phone.locator("button").click();
    const changed=await wait(m=>m.content?.includes('Updated from WebKit'));
    await render(changed);
    assert.equal(await page.locator('p').innerText(),'Updated from WebKit');
    assert.equal(await phone.locator('p').innerText(),'Updated from WebKit');
    assert.equal(await phone.locator("textarea").inputValue(),"Updated from WebKit");
    await phone.locator("select").selectOption({index:1});
    await wait(m=>m.content?.includes('"index":1'));
    assert.equal(await page.locator("select").inputValue(),"Second");
    assert.deepEqual(await page.evaluate(()=>[innerWidth,innerHeight,navigator.maxTouchPoints]),before);
    const stale = await phone.locator('button').evaluate(e=>e.relayID);
    await phone.locator('a').click();
    await wait(m=>m.type==='tabs' && m.tabs[0].url==='about:private');
    await page.goto(site+'two');
    await wait(m=>m.type==='content' && m.document!==first.document);
    send('action',{id,document:first.document,action:{node:stale}});
    await wait(m=>m.type==='rejected');
    assert.equal(await page.locator('p').innerText(),'Before');
    assert.deepEqual(requests,[]);
});
