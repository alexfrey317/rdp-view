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
    async function frame(status) {
        send({type:'frame', width:390, height:850});
        let buf = Buffer.alloc(0);
        while (buf.length < 4 || buf.length < buf.readUInt32BE() + 4) {
            const {value, done} = await stream.next();
            assert.ok(!done, 'renderer exited');
            buf = Buffer.concat([buf, value]);
        }
        assert.equal(buf[4], status);
        return buf.length;
    }
    assert.ok(await frame(0) > 1000);
    send({type:'tap', x:30, y:30});
    await frame(1);
    send({type:'text', text:'hello'});
    assert.ok(await frame(1) > 1000);
    send({type:'backspace'});
    assert.ok(await frame(1) > 1000);
    send({type:'scroll', x:40, y:300, dx:0, dy:450});
    await new Promise(resolve => setTimeout(resolve, 200));
    assert.ok(await frame(1) > 1000);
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
