const test = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');
const { spawn } = require('node:child_process');
const { readFileSync } = require('node:fs');
const { once } = require('node:events');

test('Deck frames, keyboard, scrolling, reload and unavailable server', {timeout: 30000}, async t => {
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
    let width;
    async function frame(status, command, viewport = {}) {
        send({type:'frame', width:390, height:850, ...viewport});
        if (command) send(command);
        let buf = Buffer.alloc(0);
        while (buf.length < 4 || buf.length < buf.readUInt32BE() + 4) {
            const {value, done} = await stream.next();
            assert.ok(!done, 'renderer exited');
            buf = Buffer.concat([buf, value]);
        }
        assert.equal(buf[4], status);
        if (status === 3) {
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
