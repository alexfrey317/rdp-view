const test = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');
const { spawn } = require('node:child_process');
const { readFileSync } = require('node:fs');
const { once } = require('node:events');

test('Deck frames, keyboard, scrolling, reload and unavailable server', {timeout: 30000}, async t => {
    let navigation = false;
    let compact = false;
    let chat = false;
    let tasks = false;
    let noise = false;
    let redirect = false;
    let redirected = false;
    const server = http.createServer((req, res) => {
        if (req.url === '/other') redirected = true;
        if (redirect) {
            res.writeHead(302, {location:'/other'});
            return res.end();
        }
        res.setHeader('Content-Type', 'text/html');
        if (navigation) return res.end(`<meta name="viewport" content="width=device-width">
            <body style="margin:0"><div id="app"><header id="deckbtn" style="height:80px"></header>
            <section id="view-tasks" style="height:calc(100vh - 80px);overflow:auto">
            <div id="tasks"><div class="block" data-id="a"><div class="row" style="height:100px">Task</div></div></div>
            <div style="height:1200px"></div><div class="newwrap" style="height:64px"></div>
            </section><div id="mlist" hidden style="height:calc(100vh - 180px);overflow:auto">
            <div style="height:9000px;background:linear-gradient(gray,white)">Chat</div></div>
            <div id="sheet" hidden style="position:fixed;inset:0;background:blue"></div></div>
            <script>
                const ui = {view:'tasks'}, tasksView = document.querySelector('#view-tasks');
                function openTask(id) {
                    if (id !== 'a') throw Error('wrong task');
                    ui.view = 'task'; ui.pane = 'chat';
                    tasksView.hidden = true; mlist.hidden = false;
                }
                function goBack() {
                    ui.view = 'tasks'; tasksView.hidden = false; mlist.hidden = true;
                }
                deckbtn.onclick = () => {sheet.hidden = false};
                sheet.onclick = () => {sheet.hidden = true};
            </script>`);
        if (compact) return res.end(`<meta name="viewport" content="width=device-width">
            <body style="margin:0"><div id="app"><header id="deckbtn" style="height:80px"></header>
            <section id="mlist" style="height:calc(100vh - 180px);overflow:auto">
            <div style="height:1100px;margin-bottom:20px;background:linear-gradient(white,gray)">Chat</div>
            </section></div>`);
        if (chat) return res.end(`<meta name="viewport" content="width=device-width">
            <body style="margin:0"><div id="app"><header id="deckbtn" style="height:80px">Header</header>
            <section id="mlist" style="height:calc(100vh - 180px);overflow:auto">
            <div style="height:9000px;background:linear-gradient(silver,white)">
            ${Array.from({length:150}, (_,i)=>'<div style="height:60px">Message '+i+' from your agent</div>').join('')}
            </div></section><textarea style="width:300px;height:74px;font-size:20px"></textarea></div>
            <script>
                mlist.scrollTop=mlist.scrollHeight;
                document.querySelector('textarea').oninput = event => {
                    if (event.target.value.length !== 6) return;
                    const row = document.createElement('div');
                    row.style.height = '100px';
                    row.textContent = 'New message';
                    mlist.append(row);
                    mlist.scrollTop = mlist.scrollHeight;
                };
            </script>`);
        if (tasks) return res.end(`<meta name="viewport" content="width=device-width">
            <body style="margin:0"><div id="app"><header id="deckbtn" style="height:48px"></header>
            <section id="view-tasks" style="height:calc(100vh - 48px);overflow:auto">
            <div style="height:1200px;background:linear-gradient(gray,white)"></div>
            <button class="newwrap" style="height:64px;position:sticky;bottom:0" onclick="document.querySelector('#sheet').hidden=false">Open</button>
            </section><div id="sheet" hidden onclick="this.hidden=true" style="position:fixed;inset:0;background:blue"></div></div>`);
        if (noise) {
            return res.end(`<meta name="viewport" content="width=device-width">
                <div id="app"><canvas id="deckbtn" width="1170" height="2550" style="width:390px;height:850px"></canvas></div>
                <script>
                    const ctx = document.querySelector('canvas').getContext('2d');
                    const image = ctx.createImageData(1170,2550);
                    for (let i=0;i<image.data.length;i+=4) {
                        const v = Math.random()*16777216;
                        image.data[i]=v&255; image.data[i+1]=(v>>8)&255;
                        image.data[i+2]=v>>16; image.data[i+3]=255;
                    }
                    ctx.putImageData(image,0,0);
                </script>`);
        }
        res.end(`<meta name="viewport" content="width=device-width">
            <body style="height:2400px;background:linear-gradient(white,gray)">
            <div id="app"><input id="deckbtn" style="width:200px;height:80px;font-size:24px"></div>`);
    });
    server.listen(0, '127.0.0.1');
    await once(server, 'listening');
    t.after(() => server.close());
    const code = readFileSync(__dirname + '/deck.cjs', 'utf8').replace(':3191', ':' + server.address().port);
    const child = spawn(process.execPath, ['-e', code], {cwd: __dirname, stdio: ['pipe', 'pipe', 'inherit']});
    t.after(() => child.stdin.end());
    const send = command => child.stdin.write(JSON.stringify(command) + '\n');
    const stream = child.stdout[Symbol.asyncIterator]();
    let contentHeight = 9000;
    let width, ack = 0, image, above, below, pane, prefix;

    async function frame(status, command, viewport = {}) {
        send({type:'frame', width:390, height:850, ...viewport});
        if (command) send(command);
        let buf = Buffer.alloc(0);
        while (buf.length < 4 || buf.length < buf.readUInt32BE() + 4) {
            const {value, done} = await stream.next();
            assert.ok(!done, 'renderer exited');
            buf = Buffer.concat([buf, value]);
        }
        if (status === 'settle') {
            assert.ok([0,132].includes(buf[4]));
            status = buf[4];
        }
        // Focus can be reported by a heartbeat before the caret is painted.
        if (status === 133 && buf[4] === 1 && command && buf.length === 5)
            return frame(status, null, viewport);
        assert.equal(buf[4], status);
        if (navigation) {
            if (status === 64 || (status === 0 && buf.length > 5)) {
                assert.equal(buf.readUInt16BE(5), 0xffd8, 'first screen arrives before the scroll buffer');
                ack = 0;
            } else if (status > 127) {
                const skip = status === 196 ? 16 : status === 131 ? 2 : 0;
                prefix = buf.readUInt32BE(13);
                assert.equal(buf.readUInt32BE(9), prefix ? ack : 0);
                image = Buffer.concat([prefix ? image.subarray(0,prefix) : Buffer.alloc(0), buf.subarray(17 + skip)]);
                ack = buf.readUInt32BE(5);
                if (status === 196) {
                    pane = buf.readUInt32BE(21);
                    assert.equal(image.readUInt32BE(20), 2200 * 3);
                }
                if (status === 131) assert.equal(image.readUInt32BE(20), 1444 * 3);
            }
        } else if (status === 132 || status === 133) {
            const base = buf.readUInt32BE(9);
            prefix = buf.readUInt32BE(13);
            assert.equal(base, prefix ? ack : 0);
            ack = buf.readUInt32BE(5);
            assert.equal(buf.readUInt16BE(17), 80);
            assert.equal(buf.readUInt16BE(19), 100);
            pane = buf.readUInt32BE(21);
            above = buf.readUInt32BE(25);
            below = buf.readUInt32BE(29);
            image = Buffer.concat([prefix ? image.subarray(0,prefix) : Buffer.alloc(0), buf.subarray(33)]);
            assert.equal(image.toString('ascii',1,4), 'PNG');
            const height = compact ? 1300 : viewport.height === 470 ? 890 : 2200;
            assert.equal(image.readUInt32BE(20), height * 3);
            assert.equal(above + below, contentHeight - (height - 180));
        } else if (status === 3) {
            assert.deepEqual([...buf.subarray(5,7)], [48,64]);
            assert.equal(buf.readUInt32BE(27), 1312 * 3);
        } else if (noise) {
            assert.ok(buf.length < 2097156);
            assert.equal(buf.readUInt16BE(5), 0xffd8, 'oversized PNG falls back to bounded JPEG');
        } else if (buf.length > 5) {
            assert.equal(buf.toString('ascii', 6, 9), 'PNG');
            width = buf.readUInt32BE(21);
        }
        return buf.length;
    }
    assert.ok(await frame(0) > 1000);
    assert.equal(width, 1170, 'initial image uses three pixels per point');
    assert.equal(await frame(0), 5, 'unchanged screen returns a heartbeat');
    await frame(1, {type:'tap', x:30, y:30});
    send({type:'text', text:'hello'});
    assert.ok(await frame(1) > 1000);
    send({type:'backspace'});
    assert.ok(await frame(1) > 1000);
    const start = performance.now();
    let bytes = 0;
    for (let i = 0; i < 10; ++i) {
        const length = await frame(1, {type:'scroll', x:40, y:300, dx:0, dy:80});
        assert.ok(length > 1000);
        bytes += length;
    }
    t.diagnostic('Scroll input to image (ms) ' + Math.round((performance.now() - start)/10));
    t.diagnostic('Mean PNG bytes ' + Math.round(bytes/10));
    assert.equal(width, 1170, 'scrolling preserves sharp text');
    send({type:'reload'});
    assert.ok(await frame(0) > 1000);
    await frame(0, null, {width:850, height:390, scale:3});
    assert.equal(width, 2550, 'landscape retains full width');
    await frame(0, null, {scale:2});
    assert.equal(width, 780, '2x displays receive only the pixels they need');
    tasks = true;
    send({type:'reload'});
    await frame(3, null, {localList:true});
    const tap = {type:'tap', x:20, y:1280, listHeight:1312};
    send(tap);
    send(tap);
    assert.ok(await frame(0, null, {localList:true}) > 5, 'queued double tap opens the dialog only once');
    assert.equal(await frame(0, tap, {localList:true}), 5, 'stale tap cannot hit the dialog');
    await frame(3, {type:'tap',x:20,y:300,listHeight:0}, {localList:true});
    assert.equal(width, 1170);
    assert.ok(await frame(0, {type:'tap',x:20,y:1280}, {localList:true}) > 5, 'legacy taps still work');
    tasks = false;
    chat = true;
    send({type:'reload'});
    const conversation = (status, command, base = ack) =>
        frame(status, command, {localList:true, chatWindow:true, ack:base});
    await conversation(132);
    assert.equal(below, 0);
    const shift = {type:'shift',pane,above,dy:-650};
    await conversation(132, shift);
    assert.equal(below, 499, 'window shift leaves room outside both prefetch zones');
    await conversation('settle', shift);
    assert.equal(below, 499, 'duplicate shift ignored');
    assert.equal(await conversation(0), 5, 'no transfer after settling');
    await conversation(132, {...shift, above, latest:true});
    assert.equal(below, 0);
    await conversation(133, {type:'tap',pane,above,x:40,y:2140,listHeight:2200});
    const bytesTyped = await conversation(133, {type:'text',text:'hello'});
    assert.ok(prefix > 0, 'typing reuses the acknowledged PNG prefix');
    t.diagnostic('Typing bytes ' + bytesTyped + ' of ' + image.length);
    const original = image;
    await conversation(133, null, 0);
    assert.equal(prefix, 0, 'missing acknowledgement forces a self-contained frame');
    assert.ok(image.equals(original), 'reconstructed PNG matches a full resend');
    contentHeight += 100;
    await conversation(133, {type:'text',text:'!'});
    assert.equal(below, 0, 'conversation follows appended messages');
    await frame(133, null, {height:470, chatWindow:true, localList:true, ack});
    assert.equal(prefix, 0, 'keyboard resize resets the image base');
    chat = false;
    compact = true;
    contentHeight = 1120;
    send({type:'reload'});
    await conversation(132);
    assert.equal(above + below, 0, 'a short chat fits exactly including trailing margin');
    compact = false;
    navigation = true;
    send({type:'reload'});
    const navigate = (status, command) => frame(status, command, {localList:true, chatWindow:true, navigation:true, ack});
    await navigate(131);
    await navigate(64, {type:'tap',x:24,y:110,listHeight:1444});
    await navigate(196);
    await navigate(128, {type:'tap',x:20,y:20,listHeight:2200,pane,above:0});
    await navigate(0, {type:'back'});
    await navigate(196, {type:'tap',x:20,y:20,listHeight:0});
    assert.ok(await navigate(0, {type:'back'}) > 5, 'return to list sends an immediate preview');
    await navigate(131);
    await navigate(0, {type:'back'});
    navigation = false;
    noise = true;
    send({type:'reload'});
    await frame(0);
    noise = false;
    redirect = true;
    send({type:'reload'});
    assert.equal(await frame(2), 5);
    assert.equal(redirected, false);
    server.close();
    server.closeAllConnections();
    send({type:'reload'});
    assert.equal(await frame(2), 5);
});
