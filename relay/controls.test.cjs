const {test} = require('node:test');
const assert = require('node:assert/strict');
const {chromium} = require('playwright-core');
const fs = require('node:fs');
const script = fs.readFileSync('windows-bridge/desktop.js','utf8');

async function setup(t, html) {
    const browser = await chromium.launch({executablePath:process.env.CHROMIUM});
    t.after(()=>browser.close());
    const page = await browser.newPage();
    await page.setContent('<form>'+html+'</form>');
    await page.evaluate(() => {
        window.clicks = 0;
        document.addEventListener('click',()=>clicks++);
        document.querySelector('form').onsubmit = e => {
            e.preventDefault();
            window.sent = e.submitter?.value || 'unnamed';
        };
    });
    const evaluate = action => page.evaluate('('+script+'\n)("about:blank",'+JSON.stringify(action)+')');
    const read = async () => JSON.parse(await evaluate(null)).tree.children[0].children;
    return {page,read,evaluate};
}

test('control identity includes its action and visible label', async t=>{
    const {page,read,evaluate}=await setup(t,'<input><button aria-label="Save"></button>');
    const [field,button]=await read();
    await page.evaluate(()=>{
        document.querySelector('input').type='submit';
        document.querySelector('button').setAttribute('aria-label','Delete');
    });
    await read();
    await evaluate({node:field.id,text:'queued'});
    await evaluate({node:button.id});
    assert.equal(await page.evaluate(()=>clicks),0);
});

test('submit labels distinguish the actions',async t=>{
    const {read}=await setup(t,'<input type="submit" value="Cancel"><input type="submit" value="Delete">');
    assert.deepEqual((await read()).map(n=>n.children[0]),['Cancel','Delete']);
});

test('Enter honors the form default button',async t=>{
    const {page,read,evaluate}=await setup(t,'<input><button disabled name="a" value="Save">Save</button>');
    const [field]=await read();
    const enter=()=>evaluate({node:field.id,text:'draft',commit:true,enter:true});
    await enter();
    assert.equal(await page.evaluate(()=>window.sent),undefined);
    await page.evaluate(()=>document.querySelector('button').disabled=false);
    await read();
    await enter();
    assert.equal(await page.evaluate(()=>window.sent),'Save');
});

test('form reset invalidates the local draft',async t=>{
    const {page,read,evaluate}=await setup(t,'<input>');
    const [field]=await read();
    await evaluate({node:field.id,text:'draft'});
    const [editing]=await read();
    assert.equal(editing.id,field.id);
    await page.evaluate(()=>document.querySelector('form').reset());
    const [cleared]=await read();
    assert.notEqual(cleared.id,field.id);
    assert.equal(await evaluate({node:field.id,text:'draft',enter:true}),false);
});
