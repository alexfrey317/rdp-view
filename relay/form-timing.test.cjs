const {test} = require('node:test');
const assert = require('node:assert/strict');
const {chromium,webkit} = require('playwright-core');
const fs = require('node:fs');
const script = fs.readFileSync('windows-bridge/desktop.js','utf8');

async function setup(t, html) {
    const pc = await chromium.launch({executablePath:process.env.CHROMIUM});
    t.after(()=>pc.close());
    const page = await pc.newPage();
    await page.setContent('<form>'+html+'</form>');
    await page.evaluate(()=>{
        window.sent=[];
        document.forms[0].onsubmit=e=>{
            e.preventDefault();
            sent.push(new FormData(e.target).get('quantity'));
        };
    });
    const mobile=await webkit.launch();
    t.after(()=>mobile.close());
    const phone=await mobile.newPage();
    await phone.setContent(fs.readFileSync('ios-app/Sources/RelayPage.html','utf8'));
    await phone.evaluate(()=>{
        window.queue=[];
        window.webkit={messageHandlers:{relay:{postMessage:m=>queue.push(m.action)}}};
    });
    const run = action=>page.evaluate('('+script+'\n)("about:blank",'+JSON.stringify(action)+')');
    async function refresh() {
        await phone.evaluate(data=>render('page',data),await run(null));
    }
    async function deliver() {
        const actions=await phone.evaluate(()=>queue.splice(0));
        assert(actions.length);
        for (const action of actions) await run(action);
    }
    await refresh();
    await phone.locator('input').fill('1');
    await deliver();
    return {page,phone,run,refresh,deliver,sent:()=>page.evaluate(()=>window.sent)};
}

test('missing editor cannot be submitted by a queued Save',async t=>{
    const {page,phone,refresh,deliver,sent}=await setup(t,'<input name=quantity><button>Save</button>');
    await page.locator('input').evaluate(e=>e.disabled=true);
    await refresh();
    await phone.getByText('Save').click();
    await page.locator('input').evaluate(e=>e.disabled=false);
    await refresh();
    await deliver();
    assert.deepEqual(await sent(),[]);
});

test('missing editor blocks synchronous submission from a recovery control',async t=>{
    const {page,phone,refresh,deliver,sent}=await setup(t,
        '<input name=quantity><input type=checkbox onchange="this.form.requestSubmit()"><button>Save</button>');
    await page.locator('[name=quantity]').evaluate(e=>e.hidden=true);
    await refresh();
    await phone.getByText('☐').click();
    await deliver();
    assert.equal(await page.locator('[type=checkbox]').isChecked(),true);
    assert.deepEqual(await sent(),[]);
});

test('editing survives default label changes before WebKit receives them',async t=>{
    const {phone,run,deliver,sent}=await setup(t,
        '<input name=quantity oninput="this.form.querySelector(\'button\').textContent=this.value"><button>Save</button><button>Publish</button>');
    await run(null); // Chrome has captured a new label but WebKit still holds the previous one.
    await phone.locator('input').fill('10');
    await phone.getByText('Publish').click();
    await deliver();
    assert.deepEqual(await sent(),['10']);
});
