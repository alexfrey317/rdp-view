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

test('the phone can navigate as soon as the tab appears and after page replacement', {timeout:5000}, async t => {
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
    const navigated = [];
    const done = Promise.withResolvers();
    let generation = 0, attached = false;
    const ready = new Promise(resolve => helper.stdout.on('data', chunk => {
        const match = chunk.toString().match(/Ready: (\S+)/);
        if (match) resolve(match[1]);
    }));
    [connection] = await once(server,'connection');
    const emit = (method,params) => connection.send(JSON.stringify({method,params,sessionId:'tab'+generation}));
    connection.on('message', data => {
        const {id,method,sessionId} = JSON.parse(data);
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
        if (method === 'Page.navigate') navigated.push(sessionId);
        connection.send(JSON.stringify({id,result}));
        if (navigated.length === 2) done.resolve();
    });
    phone = net.connect(path.join(root,'CoreFxPipe_'+await ready));
    const send = message => {
        const bytes = Buffer.from(JSON.stringify(message)), header = Buffer.alloc(4);
        header.writeUInt32LE(bytes.length);
        phone.write(Buffer.concat([header,bytes]));
    };
    send({type:'size',width:390,height:720});
    let bytes = Buffer.alloc(0);
    for await (const chunk of phone) {
        bytes = Buffer.concat([bytes,chunk]);
        if (bytes.length < 4 || bytes.length < bytes.readUInt32LE()+4) continue;
        const {type,id} = JSON.parse(bytes.subarray(4));
        bytes = Buffer.alloc(0);
        assert.equal(type,'tabs');
        assert(attached,'tab published before its page attached');
        send({type:'go',id,text:'https://example.org/next'});
        if (generation === 2) { await done.promise; break; }
        await once(connection,'message');
        attached = false;
        emit('Target.detachedFromTarget',{sessionId:'page1'});
    }
    assert.deepEqual(navigated,['page1','page2']);
});
