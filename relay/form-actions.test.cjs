const {test} = require('node:test');
const assert = require('node:assert/strict');
const {chromium, webkit} = require('playwright-core');
const fs = require('node:fs');
const script = fs.readFileSync('windows-bridge/desktop.js','utf8');

async function fixture(t, html) {
    const browser = await chromium.launch({executablePath:process.env.CHROMIUM});
    t.after(()=>browser.close());
    const page = await browser.newPage();
    await page.setContent('<form>'+html+'</form>');
    await page.evaluate(()=>{
        window.sent = [];
        document.forms[0].onsubmit=e=>{
            e.preventDefault();
            sent.push(e.submitter?.value || 'implicit');
        };
    });
    const run = action => page.evaluate('('+script+'\n)("about:blank",'+JSON.stringify(action)+')');
    const capture = async () => JSON.parse(await run(null));
    const controls = async () => (await capture()).tree.children[0].children;
    const sent = () => page.evaluate(()=>window.sent);
    async function phone() {
        const mobile = await webkit.launch();
        t.after(()=>mobile.close());
        const view = await mobile.newPage();
        await view.setContent(fs.readFileSync('ios-app/Sources/RelayPage.html','utf8'));
        await view.evaluate(data=>render('new',data), await run(null));
        return view;
    }
    return {page,run,controls,sent,phone};
}

test('identity changes when a button image label or submit value changes', async t=>{
    const {page,controls,run,sent}=await fixture(t,'<button value="save"><img alt="Save"></button>');
    const [save]=await controls();
    await page.locator('img').evaluate(e=>e.alt='Delete');
    const [changed]=await controls();
    await run({node:save.id});
    await page.locator('button').evaluate(e=>e.value='delete');
    await controls();
    await run({node:changed.id});
    assert.deepEqual(await sent(),[]);
});

for (const [name,html,expected] of [
    ['never skips an image submitter','<input hidden type=image><button value="delete">Delete</button>',[]],
    ['respects aria-disabled','<button value="pay">Pay</button>',[]],
    ['allows a checkbox','<input type=checkbox>', ['implicit']]
]) test('Enter '+name, async t=>{
    const {page,controls,run,sent}=await fixture(t,'<input name="q">'+html);
    const [field]=await controls();
    if(name.includes('aria-disabled')) await page.locator('button').evaluate(e=>e.setAttribute('aria-disabled','true'));
    await run({node:field.id,text:'example',commit:true,enter:true});
    assert.deepEqual(await sent(),expected);
});

test('availability blocks submitting a hidden draft on both ends', async t=>{
    const {page,controls,run,sent,phone}=await fixture(t,'<textarea name="notes"></textarea><button>Save</button>');
    const [field,save]=await controls();
    await run({node:field.id,text:'draft'});
    await page.locator('textarea').evaluate(e=>e.hidden=true);
    await run({node:save.id});
    const view=await phone();
    assert.equal(await view.locator('button').isDisabled(),true);
    assert.deepEqual(await sent(),[]);
});

for (const control of ['disabled','type=reset']) test('availability allows '+control,async t=>{
    const {phone}=await fixture(t,'<input name="q"><input '+control+'><button>Search</button>');
    const view=await phone();
    assert.equal(await view.getByText('Search').isEnabled(),true);
});
