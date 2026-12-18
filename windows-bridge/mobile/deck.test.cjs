const test = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');
const { spawn } = require('node:child_process');
const { readFileSync } = require('node:fs');
const { once } = require('node:events');

test('Deck frames, keyboard, scrolling, reload and unavailable server', {timeout: 30000}, async t => {
    let redirect = false;
    let redirected = false;
    const server = http.createServer((req, res) => {
        if (req.url === '/other') redirected = true;
        if (redirect) {
            res.writeHead(302, {location:'/other'});
            return res.end();
        }
        res.setHeader('Content-Type', 'text/html');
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
    async function frame(status, command) {
        send({type:'frame', width:390, height:850});
        if (command) send(command);
        let buf = Buffer.alloc(0);
        while (buf.length < 4 || buf.length < buf.readUInt32BE() + 4) {
            const {value, done} = await stream.next();
            assert.ok(!done, 'renderer exited');
            buf = Buffer.concat([buf, value]);
        }
        assert.equal(buf[4], status);
        if (buf.length > 5) {
            const sof = buf.indexOf(Buffer.from([0xff, 0xc0]), 5);
            assert.ok(sof >= 5, 'JPEG start of frame');
            width = buf.readUInt16BE(sof + 7);
        }
        return buf.length;
    }
    assert.ok(await frame(0) > 1000);
    assert.equal(width, 780, 'initial image uses two pixels per point');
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
    t.diagnostic('Mean JPEG bytes ' + Math.round(bytes/10));
    assert.equal(width, 390, 'scrolling uses smaller images');
    for (let attempt = 0; width !== 780 && attempt < 5; attempt++) await frame(1);
    assert.equal(width, 780, 'text sharpens after the gesture stops');
    send({type:'reload'});
    assert.ok(await frame(0) > 1000);
    redirect = true;
    send({type:'reload'});
    assert.equal(await frame(2), 5);
    assert.equal(redirected, false);
    server.close();
    server.closeAllConnections();
    send({type:'reload'});
    assert.equal(await frame(2), 5);
});
