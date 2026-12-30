// Check the published Windows executable directly, including when cross-building.
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');

test('Relay runs without a Windows console', () => {
    const exe = fs.readFileSync(process.env.RELAY_BRIDGE || 'relay/bin/Release/net9.0-windows/win-x64/publish/Relay.exe');
    const pe = exe.readUInt32LE(0x3c);
    assert.equal(exe.readUInt32LE(pe), 0x4550);
    const optionalHeader = pe + 24;
    assert.equal(exe.readUInt16LE(optionalHeader + 68), 2, 'Expected IMAGE_SUBSYSTEM_WINDOWS_GUI');
});
