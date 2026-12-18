// Run against a local checkout of Deck's static client. No live server or task data.
const {test} = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');
const {once} = require('node:events');
const {spawn} = require('node:child_process');
const {readFileSync} = require('node:fs');
const path = require('node:path');
const {chromium, webkit} = require('playwright-core');
const root = process.env.DECK_STATIC;

test('Deck mobile display with the real frontend', {skip: !root, timeout:30000}, async t => {
    const prompts = [];
    const api = {
        'api/tasks': {tasks:[{id:'a', kind:'agent', name:'Demo'}]},
        'api/archive': [],
        'api/tasks/a/panes': [{id:'p1',kind:'agent',label:'Chat'}],
        'api/panes/p1': {live:{working:true,line:'Working'}, chat:Array.from({length:90}, (_,i) => ({
            id:String(i), role:i%3?'agent':'you',
            text:'Result '+i+' The quick brown fox jumps over the lazy dog. Example conversation, with **some markup** and a line of text.'
        }))}
    };
    const server = http.createServer(async (req,res) => {
        const file = req.url.split('?')[0].slice(1) || 'index.html';
        if (file.startsWith('api/')) {
            if (file === 'api/panes/p1/prompt') {
                let body = '';
                for await (const chunk of req) body += chunk;
                prompts.push(JSON.parse(body).text);
            }
            res.setHeader('Content-Type','application/json');
            return res.end(JSON.stringify(api[file] || []));
        }
        if (!/^[\w.-]+\.(js|css|html)$/.test(file)) return res.end();
        res.setHeader('Content-Type',file.endsWith('js')?'text/javascript':file.endsWith('css')?'text/css':'text/html');
        res.end(readFileSync(path.join(root,file)));
    });
    server.listen(0,'127.0.0.1');
    await once(server,'listening');
    t.after(() => server.close());
    const code = readFileSync(path.join(__dirname,'deck.cjs'),'utf8').replace(':3191',':'+server.address().port);
    const child = spawn(process.execPath,['-e',code], {cwd:__dirname,stdio:['pipe','pipe','inherit']});
    t.after(() => child.stdin.end());
    const stream = child.stdout[Symbol.asyncIterator]();
    const useWebkit = process.env.WEBKIT;
    const browser = useWebkit ? await webkit.launch({executablePath:useWebkit}) :
        await chromium.launch({channel:process.platform === 'win32' ? 'msedge' : 'chrome'});
    t.after(() => browser.close());
    const page = await browser.newPage({viewport:{width:390,height:850}, hasTouch:true,isMobile:true});
    page.setDefaultTimeout(5000);
    const errors = [], requests = [];
    page.on('pageerror', e => errors.push(e.message));
    page.on('request', r => requests.push(r.url()));
    async function roundTrip(event) {
        child.stdin.write(JSON.stringify(event)+'\n');
        let buf = Buffer.alloc(0);
        while (buf.length < 4 || buf.length < buf.readUInt32BE()+4) {
            const {value,done} = await stream.next();
            assert.ok(!done);
            buf = Buffer.concat([buf,value]);
        }
        return buf;
    }
    await page.exposeFunction('requestFrame', async event => {
        if (event.error) { errors.push('display failure'); return ''; }
        const start = performance.now();
        const token = require('node:crypto').randomBytes(16);
        const buf = await roundTrip({...event,type:'surface',token:token.toString('hex')});
        assert.equal(buf[4],6);
        assert.deepEqual(buf.subarray(5,21),token);
        if (event.action) t.diagnostic(event.action.kind+' '+buf.length+' bytes '+Math.round(performance.now()-start)+' ms');
        return buf.subarray(21).toString();
    });
    await page.evaluate(() => window.webkit = {messageHandlers:{display:{postMessage:window.requestFrame}}});
    const html = process.env.DISPLAY_HTML || path.join(__dirname,'../../ios-app/Sources/DeckDisplay.html');
    await page.setContent(readFileSync(html,'utf8'));
    const task = page.locator('#tasks .row');
    await task.tap();
    await page.waitForSelector('#msgs > :last-child');
    assert.ok(await page.evaluate(() => atEnd(find('mlist')) && find('mlist').scrollHeight > 3000));
    await page.evaluate(() => find('mlist').scrollTop = 500);
    await page.waitForSelector('#jump');
    api['api/panes/p1'].live.line = 'Still running';
    await page.waitForFunction(() => find('liveline').textContent === 'Still running');
    assert.equal(await page.evaluate(() => find('mlist').scrollTop),500);
    await page.locator('#jump').tap();
    await page.waitForFunction(() => atEnd(find('mlist')));
    await page.locator('#text').fill('demo prompt 🪁');
    await page.locator('#send').tap();
    await page.waitForFunction(() => find('text').value === '');
    assert.deepEqual(prompts,['demo prompt 🪁']);
    await page.locator('#more').tap();
    await page.waitForSelector('#sheet.on');
    await page.evaluate(() => send('back'));
    await page.waitForFunction(() => !busy && !pending.length);
    assert.ok(await page.locator('#sheet').isVisible());
    await page.locator('#sheet').tap({position:{x:4,y:4}});
    await page.waitForSelector('#sheet',{state:'detached'});
    const gesture = (end) => page.evaluate(end => {
        const target = find('mlist');
        for (const [type,x] of [['touchstart',4],['touchmove',160],[end,160]]) {
            const e = new Event(type,{bubbles:true,cancelable:true});
            e.touches = [{clientX:x,clientY:200}];
            target.dispatchEvent(e);
        }
    },end);
    await gesture('touchcancel');
    await page.waitForFunction(() => !busy && !pending.length);
    assert.ok(await page.locator('#mlist').isVisible());
    await gesture('touchend');
    await task.waitFor();
    await page.evaluate(() => send('swipe',find('tasks').querySelector('.row'),{dx:-90}));
    await page.waitForSelector('#tasks .row.open');
    await task.tap();
    await page.waitForSelector('#tasks .row:not(.open)');
    await page.evaluate(() => stopped = true);
    await page.waitForFunction(() => !busy);
    const viewport = {width:390, height:850};
    const image = await roundTrip({...viewport,type:'frame',scale:3});
    assert.equal(image.toString('ascii',6,9),'PNG');
    const again = await roundTrip({...viewport,type:'surface',fresh:true,token:'af'.repeat(16)});
    assert.equal(again[4],6);
    assert.ok(JSON.parse(again.subarray(21)).css.includes('#app'));
    assert.deepEqual(errors,[]);
    assert.deepEqual(requests,[], 'the phone makes no network requests');
});

test('only display controls cross the boundary and stale gestures have no effect', async t => {
    const browser = await chromium.launch({channel:process.platform === 'win32' ? 'msedge' : 'chrome'});
    t.after(() => browser.close());
    const page = await browser.newPage();
    await page.route('http://127.0.0.1/', route => route.fulfill({contentType:'text/html',body:`
        <div id="app"><input type="hidden" value="excluded"><input type="password" value="excluded">
        <div style="display:none">excluded</div><iframe hidden></iframe><script>const ui={view:'task',pane:'a'}</script>
        <textarea>first</textarea><button onclick="window.clicked=true">Visible</button></div>
        <div>excluded</div>`}));
    await page.goto('http://127.0.0.1/');
    const read = args => page.evaluate(require('./surface.cjs'),args);
    const state = await read({fresh:true});
    assert.doesNotMatch(JSON.stringify(state), /excluded|onclick|window.clicked|iframe/);
    const button = state.tree[0][3].find(el => el[0] === 'button');
    const action = {session:state.session,id:button[1],kind:'tap'};
    await page.evaluate(() => document.querySelector('textarea').value = 'second');
    assert.match(JSON.stringify(await read({})), /second/);
    await page.evaluate(() => ui.pane = 'b');
    await read({action});
    assert.equal(await page.evaluate(() => !!window.clicked),false);
    const fresh = await read({fresh:true});
    await read({action});
    assert.equal(await page.evaluate(() => !!window.clicked),false);
    await read({action:{...action,session:fresh.session}});
    assert.equal(await page.evaluate(() => !!window.clicked),true);
});
