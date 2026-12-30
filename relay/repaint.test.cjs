// Linux regression test. Control the interval between selecting a tab and
// Chrome attaching its page, including a page replacement in the same tab.
const {test} = require('node:test');
const assert = require('node:assert/strict');
const {spawn} = require('node:child_process');
const {once} = require('node:events');
const fs = require('node:fs');
const net = require('node:net');
const path = require('node:path');
const {WebSocketServer} = require('ws');

for (const scenario of ['timeout','repeat','gap'])
test(scenario, {timeout:12000}, async t => {
    const root = fs.mkdtempSync('/tmp/relay-attach-');
    const server = new WebSocketServer({host:'127.0.0.1', port:0});
    await once(server,'listening');
    const profile = path.join(root,'Google','Chrome','User Data');
    fs.mkdirSync(profile,{recursive:true});
    fs.writeFileSync(path.join(profile,'DevToolsActivePort'),server.address().port + '\n/devtools/browser');
    const helper = spawn(path.resolve(__dirname,'../windows-bridge/bin/Debug/net9.0-windows/RdpViewBridge'), ['--relay'],
        {env:{...process.env,LOCALAPPDATA:root,TMPDIR:root,DOTNET_ROLL_FORWARD:'Major'}});
    let phone, connection;
    t.after(() => {
        phone?.destroy();
        helper.kill();
        connection?.terminate();
        server.close();
        fs.rmSync(root,{recursive:true,force:true});
    });
    const tick=Promise.withResolvers(), moved=Promise.withResolvers();
    const calls = [];
    const done = Promise.withResolvers();
    let generation = 0, attached = false;
    const ready = new Promise(resolve => helper.stdout.on('data', chunk => {
        const match = chunk.toString().match(/Ready: (\S+)/);
        if (match) resolve(match[1]);
    }));
    [connection] = await once(server,'connection');
    const emit = (method,params) => connection.send(JSON.stringify({method,params,sessionId:'tab'+generation}));
    connection.on('message', data => {
        const {id,method,sessionId,params} = JSON.parse(data); calls.push({method,sessionId,params});
        let result = {};
        if (method === 'Target.getBrowserContexts') result.defaultBrowserContextId = 'regular';
        if (method === 'Target.getTargets') result.targetInfos = [{
            targetId:'one',browserContextId:'regular',title:'Fixture',url:'https://example.org/',
            embedderData:{tabActive:true,tabStripIndex:0}
        }];
        if (method === 'Target.attachToTarget') result.sessionId = 'tab'+(++generation);
        if (method === 'Target.setAutoAttach') setTimeout(() => {
            attached = true;
            emit('Target.attachedToTarget',{sessionId:'page'+generation,targetInfo:{type:'page',targetId:'content'}});
        },100);
        
        if (scenario === 'timeout' && method === 'Page.stopScreencast') return;
        connection.send(JSON.stringify({id,result}));
        if (method === 'Target.getTargets' && attached) tick.resolve();
        if (method === 'Input.dispatchTouchEvent') moved.resolve();
        if (method === 'Target.detachFromTarget') done.resolve();
    });
    phone = net.connect(path.join(root,'CoreFxPipe_'+await ready));
    const send = message => {
        const bytes = Buffer.from(JSON.stringify(message)), header = Buffer.alloc(4);
        header.writeUInt32LE(bytes.length);
        phone.write(Buffer.concat([header,bytes]));
    };
    send({type:'size',width:390,height:720});
    await once(phone,'data');
    if (scenario === 'timeout') {
        phone.end();
        await done.promise;
        assert(calls.some(c=>c.method==='Emulation.clearDeviceMetricsOverride'));
        assert.equal(calls.filter(c=>c.method==='Emulation.setTouchEmulationEnabled').at(-1).params.enabled,false);
        return;
    }
    const delay = require('node:timers/promises').setTimeout;
    const frame = (color,preview=false) => {
        const jpeg = Buffer.alloc(512,color);
        jpeg.writeUInt16BE(0xffd8); jpeg.writeUInt16BE(0xffc0,2);
        jpeg.writeUInt16BE(preview ? 540 : 2160,7); jpeg.writeUInt16BE(preview ? 293 : 1170,9);
        connection.send(JSON.stringify({method:'Page.screencastFrame',sessionId:'page1',
            params:{sessionId:1,data:jpeg.toString('base64'),metadata:{scrollOffsetX:0,scrollOffsetY:0}}}));
    };
    frame(1);
    await once(phone,'data');
    send({type:'ack',seq:1});
    await tick.promise;
    send({type:'touchMove',id:1,points:[{x:120,y:300}]});
    await moved.promise;
    frame(scenario==='repeat' ? 1 : 2);
    await delay(10);
    const casts = () => calls.filter(c=>c.method==='Page.startScreencast').map(c=>c.params.maxHeight);
    if (scenario==='repeat') {
        assert.deepEqual(casts(),[2700],'identical frame lowered quality');
    } else {
        assert.deepEqual(casts(),[2700,540]);
        frame(3,true);
        await delay(290);
        assert.deepEqual(casts(),[2700,540],'compositor gap restored quality in mid-scroll');
        frame(4,true);
        await delay(900);
        assert.deepEqual(casts(),[2700,540,2700]);
    }
});
