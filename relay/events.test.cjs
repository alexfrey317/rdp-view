const test = require('node:test');
const assert = require('node:assert/strict');
const vm = require('node:vm');
const fs = require('node:fs');

// Control the order of Chrome events that can race with phone input.
function fixture() {
    const event = () => ({addListener(fn) { this.fire = fn; }});
    const sent = [];
    const port = {onMessage: event(), onDisconnect: event(), postMessage: m => sent.push(m)};
    let current = {id: 1, active: true, windowId: 1, url: 'https://example.org'};
    const chrome = {
        action: {onClicked: event()},
        runtime: {onStartup: event(), onInstalled: event(), connectNative: () => port},
        tabs: {onActivated: event(), onCreated: event(), onRemoved: event(), onMoved: event(),
            onAttached: event(), onReplaced: event(), onUpdated: event(),
            query: async () => [current], create: async () => current = {...current, id: 2}},
        windows: {onFocusChanged: event(), getLastFocused: async () => ({id: 1})},
        debugger: {onEvent: event(), onDetach: event(), attach: async tab => sent.push({attached:tab.tabId}),
            detach: async () => {}, sendCommand: async (_, method, p) => {
                if (method === 'Runtime.evaluate') {
                    const input = {matches: () => true};
                    const iframe = {matches: selector => selector.includes('iframe'), contentDocument:{activeElement:input}};
                    const value = vm.runInNewContext(p.expression, {document:{activeElement:iframe}});
                    return {result:{value}};
                }
            }}
    };
    const ctx = vm.createContext({chrome, setTimeout: () => {}});
    vm.runInContext(fs.readFileSync(__dirname + '/extension/relay.js', 'utf8'), ctx);
    chrome.runtime.onStartup.fire();
    const command = async (type, fields) => {
        port.onMessage.fire({type, ...fields});
        await vm.runInContext('serial', ctx);
    };
    return {chrome, sent, command, port, ctx};
}

test('sharing stays off after Chrome cancels and the keyboard resizes', async () => {
    const {chrome, sent, command} = fixture();
    await command('size');
    chrome.debugger.onDetach.fire({tabId:1},'canceled_by_user');
    await command('size');
    assert.equal(sent.filter(m => m.attached).length,1);
});

test('sharing begins with a fresh tab list even after a late refresh', async () => {
    const {chrome, sent, command, port, ctx} = fixture();
    const query = chrome.tabs.query;
    let release;
    chrome.tabs.query = () => new Promise(resolve => { release = () => resolve(query()); });
    const pending = command('size');
    await new Promise(resolve => setImmediate(resolve));
    port.onDisconnect.fire();
    release();
    await pending;
    await vm.runInContext('serial',ctx);
    chrome.tabs.query = query;
    sent.length = 0;
    chrome.action.onClicked.fire();
    await command('size');
    assert.equal(sent[0]?.type,'tabs');
});

test('input in a frame summons the keyboard', async () => {
    const {sent, command} = fixture();
    await command('size');
    await command('touchEnd',{id:1,points:[]});
    assert.ok(sent.some(m => m.type === 'keyboard' && m.visible));
});

test('input for a new tab waits for its actual ID', async () => {
    const {sent, command} = fixture();
    await command('size');
    await command('new');
    assert.equal(sent.find(m => m.type === 'created')?.id, 2);
});
