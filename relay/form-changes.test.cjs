const {test} = require('node:test');
const assert = require('node:assert/strict');
const {chromium, webkit} = require('playwright-core');
const fs = require('node:fs');
const script = fs.readFileSync('windows-bridge/desktop.js','utf8');

async function setup(t, html) {
    const browser = await chromium.launch({executablePath:process.env.CHROMIUM});
    t.after(()=>browser.close());
    const page = await browser.newPage();
    await page.setContent(html);
    await page.evaluate(()=>{
        window.sent = [];
        document.addEventListener('submit',e=>{
            e.preventDefault();
            sent.push(e.target.id + '/' + (e.submitter?.value || 'implicit'));
        });
    });
    const run = action => page.evaluate('('+script+'\n)("about:blank",'+JSON.stringify(action)+')');
    const read = async () => JSON.parse(await run(null)).tree.children[0].children;
    const sent = () => page.evaluate(()=>window.sent);
    return {page,run,read,sent};
}

test('queued tap cannot cross forms or a disabled capture',async t=>{
    const {page,run,read,sent}=await setup(t,'<form id=a><button value="save">Save</button></form><form id=b></form>');
    const [save]=await read();
    const button=page.locator('button');
    await button.evaluate(e=>e.setAttribute('form','b'));
    await run({node:save.id});
    const [other]=await read();
    await run({node:save.id});
    await button.evaluate(e=>e.disabled=true);
    await read();
    await button.evaluate(e=>{e.disabled=false; e.value=e.textContent='Delete'});
    await read();
    await run({node:other.id});
    assert.deepEqual(await sent(),[]);
});

for (const when of ['in flight','recaptured','in change handler']) test('queued Enter keeps the displayed default '+when,async t=>{
    const {page,run,read,sent}=await setup(t,'<form id=a><input><button value="save">Save</button><button value="delete">Delete</button></form>');
    const [input]=await read();
    if (when==='in flight') await page.locator('button').first().evaluate(e=>e.remove());
    if (when==='recaptured') {
        await page.locator('button').first().evaluate(e=>e.value=e.textContent='Delete');
        await read();
    }
    if (when==='in change handler') await page.evaluate(()=>{
        document.querySelector('input').onchange=()=>document.querySelector('button').remove();
    });
    await run({node:input.id,text:'message',commit:true,enter:true});
    assert.deepEqual(await sent(),[]);
});

test('draft survives disable and hide without locking checkbox and reset',async t=>{
    const {page,run,read,sent}=await setup(t,'<form id=a><textarea name=notes></textarea><input type=checkbox checked><input type=reset value=Reset><button>Save</button></form>');
    const [field]=await read();
    await run({node:field.id,text:'draft'});
    await page.locator('textarea').evaluate(e=>e.disabled=true);
    await read();
    await page.locator('textarea').evaluate(e=>{e.hidden=true;e.disabled=false});
    const mobile=await webkit.launch();
    t.after(()=>mobile.close());
    const view=await mobile.newPage();
    await view.setContent(fs.readFileSync('ios-app/Sources/RelayPage.html','utf8'));
    const render=async()=>view.evaluate(data=>render('test',data),await run(null));
    await render();
    const [check,reset,save]=await read();
    await run({node:save.id});
    assert.deepEqual(await sent(),[]);
    assert.equal(await view.getByText('Save').isDisabled(),true);
    assert.equal(await view.locator('button:enabled').count(),2);
    assert.equal(await run({node:check.id}),true);
    assert.equal(await page.locator('[type=checkbox]').isChecked(),false);
    assert.equal(await run({node:reset.id}),true);
    await render();
    assert.equal(await view.getByText('Save').isEnabled(),true);
    assert.equal(await page.locator('textarea').inputValue(),'');
});

test('implicit Enter matches Chrome for one text field and a hidden date',async t=>{
    const {page,run,read,sent}=await setup(t,'<form id=a><input name=q><input type=date hidden></form>');
    const [input]=await read();
    await page.locator('[name=q]').press('Enter');
    assert.deepEqual(await sent(),['a/implicit']);
    await run({node:input.id,text:'query',commit:true,enter:true});
    assert.deepEqual(await sent(),['a/implicit','a/implicit']);
});
